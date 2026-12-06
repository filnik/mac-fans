import Foundation

/// Sparkle's permission window also lets the user agree to checks alone.
struct UpdatePreferences: Equatable {
    var checks = false
    var downloads = false
    var automatic: Bool { checks && downloads }

    @MainActor
    static func setAutomatic(_ on: Bool, on updater: UpdateOptions) {
        guard updater.automaticallyChecksForUpdates != on || updater.automaticallyDownloadsUpdates != on else { return }
        // Sparkle ignores download changes while checks are disabled.
        if on { updater.automaticallyChecksForUpdates = true }
        updater.automaticallyDownloadsUpdates = on
        if !on { updater.automaticallyChecksForUpdates = false }
    }
}

@MainActor
protocol UpdateOptions: AnyObject {
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
}

struct UpdateSettings {
    var available = false
    var canCheck = false
    var preferences = UpdatePreferences()
    var version: AppVersion? = .bundle
}

extension StatusV2 {
    /// How long after the app sent `manual` this status may not show it yet: fancurve writes it at its next cycle.
    static let manualSettle = 6.0

    func canUpdateService(automatically: Bool, callIdle: Bool, app: AppVersion?, manualSent: Date? = nil, now: Date = .now) -> Bool {
        serviceUpdateWait(automatically: automatically, callIdle: callIdle, app: app, manualSent: manualSent, now: now) == nil
    }

    /// Why the automatic service update waits, for the log; nil when it can start.
    func serviceUpdateWait(automatically: Bool, callIdle: Bool, app: AppVersion?, manualSent: Date? = nil, now: Date = .now) -> ServiceUpdateWait? {
        guard automatically else { return .automaticOff }
        guard callIdle else { return .call }
        guard !isQuiet else { return .quiet }
        guard !manual.active else { return .manual }
        guard let app else { return .noAppVersion }
        if let manualSent, abs(now.timeIntervalSince(manualSent)) < Self.manualSettle { return .manualJustSent }
        // A v2 service without a build predates service version reporting.
        return service?.isOlder(than: app) ?? true ? nil : .notOlder
    }
}

enum ServiceUpdateWait: String, Sendable {
    case automaticOff = "automatic updates are off", call = "a call, or the microphone is not free", quiet = "quiet is on"
    case manual = "manual mode", noAppVersion = "the app's version is unknown", manualJustSent = "manual was just sent"
    case notOlder = "the service is not older than the app"
}
