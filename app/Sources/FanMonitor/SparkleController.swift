import Foundation
import Observation
import Security
import Sparkle

extension SPUUpdater: UpdateOptions {}

@MainActor
@Observable
final class SparkleController {
    private(set) var settings = UpdateSettings()
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Sparkle holds its delegate weakly.
    @ObservationIgnored private let log: UpdateLog
    @ObservationIgnored private let notice: UpdateNotice

    init(notice: UpdateNotice = UpdateNotice()) {
        self.notice = notice
        log = UpdateLog(notice: notice)
        settings.notify = notice.enabled
        log.onStaged = { [weak self] in
            guard let updater = self?.controller?.updater else { return }
            self?.refresh(updater)
        }
    }

    /// An update downloaded in the background waits for `StagedUpdateDecision`.
    var hasStagedUpdate: Bool { log.staged != nil }

    /// A quiet moment: install the downloaded update and relaunch.
    func installStaged() { log.installStaged(byItself: true) }

    /// Match the release identity trusted by fancurve. Re-signing a release ad hoc also disables updates.
    static func isDistribution() -> Bool {
        let rule = """
        identifier "dev.neednerd.fanmonitor" and anchor apple generic and
        certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and
        certificate leaf[subject.OU] = "V82MZ523W9"
        """
        var requirement: SecRequirement?
        var code: SecCode?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// Without Sparkle (scripts/run.sh leaves it out) nothing starts, also in a local build signed with that identity.
    func start() {
        guard controller == nil, Self.isDistribution(), NSClassFromString("SPUStandardUpdaterController") != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: log, userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        updater.userAgentString = "Fan Monitor"
        if updater.sendsSystemProfile { updater.sendsSystemProfile = false }
        observe(updater)
        controller.startUpdater()
        refresh(updater)
    }

    /// The harness exercises the same three observations on an unstarted Sparkle updater.
    func observe(_ updater: SPUUpdater) {
        let keys = [\SPUUpdater.automaticallyChecksForUpdates, \.automaticallyDownloadsUpdates, \.canCheckForUpdates]
        observations = keys.map { key in
            updater.observe(key) { [weak self] updater, _ in
                Task { @MainActor in self?.refresh(updater) }
            }
        }
    }

    private func refresh(_ updater: SPUUpdater) {
        settings = UpdateSettings(available: true, canCheck: updater.canCheckForUpdates || log.staged != nil, preferences: UpdatePreferences(
            checks: updater.automaticallyChecksForUpdates, downloads: updater.automaticallyDownloadsUpdates),
            notify: notice.enabled)
    }

    /// Once at launch, after `start` and after the notification categories are registered.
    func announceInstalledUpdate() {
        guard controller != nil, let version = notice.versionToAnnounce(.bundle) else { return }
        AppLog.updates.notice("announcing the update installed by itself")
        UpdatedNotice.post(version: version)
    }

    func setNotify(_ on: Bool) {
        notice.enabled = on
        settings.notify = on
    }

    /// A button on the "Fan Monitor updated" notification.
    func answerNotice(action: String) {
        if action == UpdatedNotice.dontShow { setNotify(false) }
    }

    func setAutomatic(_ on: Bool) {
        guard let updater = controller?.updater else { return }
        UpdatePreferences.setAutomatic(on, on: updater)
        refresh(updater)
    }

    /// While a downloaded update waits it holds Sparkle's session, which greys the button: the button installs it.
    func check() {
        guard let controller else { return }
        if log.staged != nil { return log.installStaged(byItself: false) }
        guard controller.updater.canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }
}

/// Sparkle's checks, finds, installs and failures in the unified log. It answers two questions, when to ask about
/// automatic updates and who installs an update downloaded in the background; every other answer is Sparkle's
/// default. Versions go out as build numbers; the appcast's other text stays out. It also tells `UpdateNotice` which
/// installs were silent.
@MainActor
final class UpdateLog: NSObject, SPUUpdaterDelegate {
    private let notice: UpdateNotice
    /// The update downloaded in the background: its build, and Sparkle's block that installs it and relaunches.
    private(set) var staged: (build: Int?, install: () -> Void)?
    /// The app installed it at a quiet moment, not the user: the relaunch keeps the build for the notice.
    private var installingByItself = false
    var onStaged: (() -> Void)?

    init(notice: UpdateNotice) {
        self.notice = notice
    }

    /// Once: the block may be called again only after a cancelled termination, which this app never does.
    func installStaged(byItself: Bool) {
        guard let staged else { return }
        self.staged = nil
        installingByItself = byItself
        let who = byItself ? "at a quiet moment" : "from Check for Updates"
        AppLog.updates.notice("installing downloaded build \(staged.build ?? -1, privacy: .public) \(who, privacy: .public)")
        staged.install()
    }

    nonisolated static func name(_ check: SPUUpdateCheck) -> String {
        switch check {
        case .updates: "by the user"
        case .updatesInBackground: "in the background"
        case .updateInformation: "for information"
        @unknown default: "kind \(check.rawValue)"
        }
    }

    nonisolated static func name(noUpdate reason: Int?) -> String {
        switch reason.flatMap({ SPUNoUpdateFoundReason(rawValue: OSStatus($0)) }) {
        case .onLatestVersion?: "on the latest version"
        case .onNewerThanLatestVersion?: "newer than the latest"
        case .systemIsTooOld?: "macOS too old for the latest"
        case .systemIsTooNew?: "macOS too new for the latest"
        case .hardwareDoesNotSupportARM64?: "hardware without arm64"
        default: "reason unknown"
        }
    }

    /// Sparkle asks about automatic updates from the second launch; the user (6/12) wants it asked at the first.
    /// Not called once the question has been answered, or after **Automatic updates** was set in Settings.
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        AppLog.updates.notice("asking about automatic updates")
        return true
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        AppLog.updates.notice("check started \(Self.name(updateCheck), privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        AppLog.updates.notice("update found: build \(Int(item.versionString) ?? -1, privacy: .public)")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let reason = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? Int
        AppLog.updates.notice("no update: \(Self.name(noUpdate: reason), privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        AppLog.updates.notice("downloaded build \(Int(item.versionString) ?? -1, privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        AppLog.updates.error("download of build \(Int(item.versionString) ?? -1, privacy: .public) failed: \(LogCode(error).description, privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        AppLog.updates.notice("installing build \(Int(item.versionString) ?? -1, privacy: .public)")
    }

    /// Only for an update downloaded in the background. Sparkle alone would install it on quit; YES keeps the block for
    /// `StagedUpdateDecision`, and stops Sparkle's checks until then. Sparkle still installs it if the app quits first.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        stage(build: Int(item.versionString), install: immediateInstallationBlock)
        return true
    }

    func stage(build: Int?, install: @escaping () -> Void) {
        AppLog.updates.notice("build \(build ?? -1, privacy: .public) downloaded: installs at a quiet moment, or on quit")
        notice.stagedSilently(build: build)
        staged = (build, install)
        onStaged?()
    }

    /// Install and Relaunch, also for an update first staged to install on quit; and the quiet-moment install.
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        if !installingByItself { notice.userInstalled() }
    }

    /// Sparkle ends a check that found nothing with SUNoUpdateError: "no update: …" has said it already.
    nonisolated static func isNoUpdate(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        installingByItself = false
        guard !Self.isNoUpdate(error) else { return }
        AppLog.updates.error("update aborted: \(LogCode(error).description, privacy: .public)")
    }

    /// The cycle that held a downloaded update has ended too: its block no longer installs anything.
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        staged = nil
        guard let error, !Self.isNoUpdate(error) else { return }
        AppLog.updates.notice("check \(Self.name(updateCheck), privacy: .public) ended: \(LogCode(error).description, privacy: .public)")
    }
}
