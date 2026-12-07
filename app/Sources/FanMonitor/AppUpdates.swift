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
    /// **Notify after an automatic update**.
    var notify = true
    var version: AppVersion? = .bundle
}

/// When to say "Fan Monitor updated": at the first launch of a build Sparkle installed by itself on quit. The old
/// version records the build when Sparkle stages it silently (`willInstallUpdateOnQuit`) and forgets it when the user
/// chooses Install and Relaunch instead. Each key holds one number or flag.
struct UpdateNotice {
    static let enabledKey = "notifyAfterAutomaticUpdate"
    static let stagedKey = "silentUpdateBuild"
    static let launchedKey = "lastLaunchedBuild"

    var defaults: UserDefaults = .standard

    /// On by default; **Don’t Show Again** turns it off.
    var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    /// Sparkle downloaded `build` and installs it when the app quits, without asking.
    func stagedSilently(build: Int?) {
        guard let build else { return }
        defaults.set(build, forKey: Self.stagedKey)
    }

    /// Install and Relaunch: the user installed it and knows.
    func userInstalled() { defaults.removeObject(forKey: Self.stagedKey) }

    /// At launch: the version to announce, or nil after a first launch, the same build again or an update the user
    /// installed. Remembers this build, and drops a staged build once this one has reached it.
    func versionToAnnounce(_ app: AppVersion?) -> String? {
        guard let app else { return nil }
        let previous = defaults.object(forKey: Self.launchedKey) as? Int
        let staged = defaults.object(forKey: Self.stagedKey) as? Int
        defaults.set(app.build, forKey: Self.launchedKey)
        if let staged, app.build >= staged { userInstalled() }
        guard enabled, let previous, previous != app.build, staged == app.build else { return nil }
        return app.version
    }
}

extension StatusV2 {
    /// How long after the app sent `manual` this status may not show it yet: fancurve writes it at its next cycle.
    static let manualSettle = 6.0

    func canUpdateService(callIdle: Bool, app: AppVersion?, manualSent: Date? = nil, now: Date = .now) -> Bool {
        serviceUpdateWait(callIdle: callIdle, app: app, manualSent: manualSent, now: now) == nil
    }

    /// Why the automatic service update waits, for the log; nil when it can start.
    /// Whatever **Automatic updates** says: the user installed this app, and the service is part of it (6/12).
    func serviceUpdateWait(callIdle: Bool, app: AppVersion?, manualSent: Date? = nil, now: Date = .now) -> ServiceUpdateWait? {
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
    case call = "a call, or the microphone is not free", quiet = "quiet is on"
    case manual = "manual mode", noAppVersion = "the app's version is unknown", manualJustSent = "manual was just sent"
    case notOlder = "the service is not older than the app"
}
