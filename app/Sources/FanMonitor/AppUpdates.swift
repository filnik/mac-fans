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

/// When to say "Fan Monitor updated": at the first launch of a build installed by itself, at a quiet moment or on quit.
/// The old version records the build when Sparkle stages it silently (`willInstallUpdateOnQuit`) and forgets it when
/// the user installs it instead (Install and Relaunch, or Check for Updates… while it waits). Each key holds one number
/// or flag.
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
    /// The longest the heat holds the automatic service update back. The update leaves the fans with macOS for a few
    /// seconds, and macOS already raises them on a hot chip; a build or a render rarely keeps the chip hot that long,
    /// and an older service that may be what the update fixes should not run for the rest of a long job.
    static let heatCap: TimeInterval = 15 * 60

    func canUpdateService(callIdle: Bool, app: AppVersion?, manualSent: Date? = nil, hotSince: Date? = nil, now: Date = .now) -> Bool {
        serviceUpdateWait(callIdle: callIdle, app: app, manualSent: manualSent, hotSince: hotSince, now: now) == nil
    }

    /// Why the automatic service update waits, for the log; nil when it can start.
    /// Whatever **Automatic updates** says: the user installed this app, and the service is part of it (6/12).
    /// `hotSince`: since when the heat has held it back without a break (`HeatHold`), nil on a cool chip.
    func serviceUpdateWait(
        callIdle: Bool, app: AppVersion?, manualSent: Date? = nil, hotSince: Date? = nil, now: Date = .now
    ) -> ServiceUpdateWait? {
        guard callIdle else { return .call }
        guard !isQuiet else { return .quiet }
        guard !manual.active else { return .manual }
        guard let app else { return .noAppVersion }
        if let manualSent, abs(now.timeIntervalSince(manualSent)) < Self.manualSettle { return .manualJustSent }
        // A v2 service without a build predates service version reporting.
        guard service?.isOlder(than: app) ?? true else { return .notOlder }
        // A clock set back counts the same way: it does not hold the update for hours.
        if let hotSince, abs(now.timeIntervalSince(hotSince)) < Self.heatCap { return .heat }
        return nil
    }
}

enum ServiceUpdateWait: String, Sendable {
    case call = "a call, or the microphone could not be read", quiet = "quiet is on"
    case manual = "manual mode", noAppVersion = "the app's version is unknown", manualJustSent = "manual was just sent"
    case notOlder = "the service is not older than the app"
    case heat = "the fans are above Apple's speed or the chip is hot"
    case noStatus = "no status from the service"
}

/// The automatic service update at each status (S01): whether it may start, and the log line when the decision
/// changes. Apart from the app delegate, so that it can be tested.
struct ServiceUpdateDecision {
    /// What the app knows at one status.
    struct Inputs {
        var link: DaemonLink
        var status: FancurveStatus?
        /// The status is the one written before the last sleep, still in its grace after the wake: nothing is decided on it.
        var fromBeforeWake = false
        var callIdle: Bool
        /// Quiet is held until turned off: it, not a call, is why `callIdle` is false.
        var quietHeld = false
        /// The microphone has given its first reading; `readable`: the last one was not unknown; `inCall`: not free.
        var microphoneRead = true
        var microphoneReadable = true
        var inCall = false
        var manualSent: Date?
        var app: AppVersion?
    }

    private(set) var heat = HeatHold()
    private var said = LogChanges<String>()

    /// Time asleep is not time hot: the heat hold starts again from the first status after the wake.
    mutating func wake() { heat = HeatHold() }

    /// The line to log, when the decision changed, and whether the update may start now.
    mutating func step(_ inputs: Inputs, now: Date) -> (line: String?, start: Bool) {
        guard !inputs.fromBeforeWake else { return (nil, false) }
        let hotSince = heat.update(hot: inputs.status?.heatHoldsServiceUpdate == true, now: now)
        let v2 = inputs.status?.v2
        let wait = v2?.serviceUpdateWait(
            callIdle: inputs.callIdle, app: inputs.app, manualSent: inputs.manualSent, hotSince: hotSince, now: now)
        let start = inputs.link == .needsUpdate && v2 != nil && wait == nil
        // Before the first microphone reading the call wait means only "not read yet": the reading follows at once.
        guard inputs.microphoneRead else { return (nil, start) }
        let decision = Self.text(
            link: inputs.link, wait: v2 == nil ? .noStatus : wait, hotSince: hotSince,
            microphoneReadable: inputs.microphoneReadable, inCall: inputs.inCall, quietHeld: inputs.quietHeld)
        guard said.changed(decision), !decision.isEmpty else { return (nil, start) }
        let detail = wait == .heat ? inputs.status?.heatDetail ?? "" : ""
        return ("automatic service update " + decision + detail, start)
    }

    /// The fresh status, read again right before the update begins.
    mutating func allows(_ fresh: FancurveStatus?, callIdle: Bool, manualSent: Date?, app: AppVersion?, now: Date) -> Bool {
        guard let fresh else { return false }
        let hotSince = heat.update(hot: fresh.heatHoldsServiceUpdate, now: now)
        return fresh.v2?.canUpdateService(callIdle: callIdle, app: app, manualSent: manualSent, hotSince: hotSince, now: now) == true
    }

    /// The decision in words; empty when nothing holds the update back, since `updateAutomatically` then says whether
    /// it begins or why it is skipped.
    static func text(link: DaemonLink, wait: ServiceUpdateWait?, hotSince: Date?, microphoneReadable: Bool, inCall: Bool, quietHeld: Bool = false) -> String {
        let cap = Int(StatusV2.heatCap / 60)
        switch link {
        case .ready: return "not needed: the service is up to date"
        case .notRunning: return "not possible: the service is not running"
        case .outdated: return "not possible: the service predates status version 2, Repair updates it"
        case .needsUpdate:
            switch wait {
            // Said once, when the cap let it go.
            case nil: return hotSince == nil ? "" : "goes ahead: still hot after \(cap) min of waiting"
            case .call? where quietHeld: return "waits: quiet is held until it is turned off (Stay Quiet or Quiet Fans)"
            case .call?:
                return "waits: " + (!microphoneReadable ? "the microphone could not be read"
                    : inCall ? "a call, the microphone is in use" : "a call, ending once the microphone has been free for 15 s")
            case .heat?: return "waits: \(ServiceUpdateWait.heat.rawValue), up to \(cap) min"
            case let wait?: return "waits: \(wait.rawValue)"
            }
        }
    }
}

enum StagedUpdateWait: String, Sendable {
    case automaticOff = "Automatic updates is off", panel = "the panel is open"
    case panelJustClosed = "the panel closed less than 2 min ago"
    case call = "a call, or the microphone could not be read", quiet = "quiet is on"
    case manual = "manual mode", manualJustSent = "manual was just sent"
    case heat = "the fans are above Apple's speed or the chip is hot"
}

/// When the update Sparkle downloaded in the background installs and relaunches the app. Sparkle alone installs it on
/// quit, and a menu bar app quits at logout (7 Dec 2026: four releases, none installed by itself). It waits for what
/// the service update waits for, which follows the relaunch, and for the panel to stay closed for 2 minutes, so that it
/// never relaunches under the user's hands. Checked at each status while an update waits.
struct StagedUpdateDecision {
    /// The user may open the panel again a moment after closing it.
    static let panelGrace: TimeInterval = 2 * 60

    struct Inputs {
        /// **Automatic updates**: turned off after the download, the update installs on quit as Sparkle does.
        var automatic: Bool
        /// The panel, which holds Settings.
        var panelOpen: Bool
        var status: FancurveStatus?
        /// As for the service update, nothing is decided on the status from before the sleep.
        var fromBeforeWake = false
        var callIdle: Bool
        /// Quiet is held until turned off: it, not a call, is why `callIdle` is false.
        var quietHeld = false
        /// Before the first microphone reading the call wait means only "not read yet": nothing is logged.
        var microphoneRead = true
        var manualSent: Date?
    }

    private(set) var heat = HeatHold()
    /// Since when the panel has been closed without a break, nil while it is open: each opening starts it again.
    private(set) var closedSince: Date?
    private var said = LogChanges<String>()

    mutating func wake() { heat = HeatHold() }

    /// Why the downloaded update waits; nil when it may install now. Without a status no service runs the fans, and
    /// the relaunch leaves them alone: then only the call, the panel and the setting count.
    static func wait(_ inputs: Inputs, closedSince: Date?, hotSince: Date?, now: Date) -> StagedUpdateWait? {
        guard inputs.automatic else { return .automaticOff }
        guard !inputs.panelOpen else { return .panel }
        // A clock set back counts the same way, here and for the heat: it does not hold the update for hours.
        guard let closedSince, abs(now.timeIntervalSince(closedSince)) >= panelGrace else { return .panelJustClosed }
        guard inputs.callIdle else { return inputs.quietHeld ? .quiet : .call }
        if let v2 = inputs.status?.v2 {
            guard !v2.isQuiet else { return .quiet }
            guard !v2.manual.active else { return .manual }
        }
        if let sent = inputs.manualSent, abs(now.timeIntervalSince(sent)) < StatusV2.manualSettle { return .manualJustSent }
        if let hotSince, abs(now.timeIntervalSince(hotSince)) < StatusV2.heatCap { return .heat }
        return nil
    }

    /// The line to log, when the decision changed, and whether to install now. The panel clock starts at the first
    /// step that finds the panel closed: a fresh decision, when an update has just been downloaded, waits 2 minutes too.
    mutating func step(_ inputs: Inputs, now: Date) -> (line: String?, install: Bool) {
        if inputs.panelOpen { closedSince = nil } else if closedSince == nil { closedSince = now }
        guard !inputs.fromBeforeWake else { return (nil, false) }
        let hotSince = heat.update(hot: inputs.status?.heatHoldsServiceUpdate == true, now: now)
        let wait = Self.wait(inputs, closedSince: closedSince, hotSince: hotSince, now: now)
        guard inputs.microphoneRead || wait != .call else { return (nil, false) }
        let cap = Int(StatusV2.heatCap / 60)
        let text = switch wait {
        case nil: hotSince == nil ? "installs now" : "installs now: still hot after \(cap) min of waiting"
        case .heat?: "waits: \(StagedUpdateWait.heat.rawValue), up to \(cap) min"
        case let wait?: "waits: \(wait.rawValue)"
        }
        guard said.changed(text) else { return (nil, wait == nil) }
        let detail = wait == .heat ? inputs.status?.heatDetail ?? "" : ""
        return ("downloaded update " + text + detail, wait == nil)
    }
}

/// Since when the heat has held the automatic service update back without a break: the first status that showed it,
/// until one that doesn't.
struct HeatHold: Sendable, Equatable {
    private(set) var since: Date?

    /// `hot`: the latest status shows heat (`FancurveStatus.heatHoldsServiceUpdate`).
    mutating func update(hot: Bool, now: Date) -> Date? {
        if !hot { since = nil } else if since == nil { since = now }
        return since
    }
}
