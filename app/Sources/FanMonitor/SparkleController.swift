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
    @ObservationIgnored private let log = UpdateLog()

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

    func start() {
        guard controller == nil, Self.isDistribution() else { return }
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
        settings = UpdateSettings(available: true, canCheck: updater.canCheckForUpdates, preferences: UpdatePreferences(
            checks: updater.automaticallyChecksForUpdates, downloads: updater.automaticallyDownloadsUpdates))
    }

    func setAutomatic(_ on: Bool) {
        guard let updater = controller?.updater else { return }
        UpdatePreferences.setAutomatic(on, on: updater)
        refresh(updater)
    }

    func check() {
        guard let controller, controller.updater.canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }
}

/// Sparkle's checks, finds, installs and failures in the unified log. It answers one question, when to ask about
/// automatic updates; every other answer is Sparkle's default. Versions go out as build numbers; the appcast's other
/// text stays out.
@MainActor
final class UpdateLog: NSObject, SPUUpdaterDelegate {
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

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        AppLog.updates.error("update aborted: \(LogCode(error).description, privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard let error else { return }
        AppLog.updates.notice("check \(Self.name(updateCheck), privacy: .public) ended: \(LogCode(error).description, privacy: .public)")
    }
}
