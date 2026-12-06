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
        guard automatically, callIdle, !isQuiet, !manual.active, let app else { return false }
        if let manualSent, abs(now.timeIntervalSince(manualSent)) < Self.manualSettle { return false }
        // A v2 service without a build predates service version reporting.
        return service?.isOlder(than: app) ?? true
    }
}
