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
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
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
