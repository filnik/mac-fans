import Foundation

/// The "During calls" setting.
enum CallSetting: String, Sendable, CaseIterable {
    case ask, always, off

    static let defaultsKey = "duringCalls"

    var label: String {
        switch self {
        case .ask: String(localized: "Ask", comment: "During calls: ask each time")
        case .always: String(localized: "Always", comment: "During calls: quiet the fans every time")
        case .off: String(localized: "calls.off", defaultValue: "Off", comment: "During calls: never quiet the fans")
        }
    }
}

/// A browser or a call app is using the microphone. `app` is nil when macOS only says that somebody is
/// (macOS 14.0 and 14.1).
struct MicrophoneUse: Sendable, Equatable {
    var app: String?
}

/// What the detector reads at the microphone. `unknown`: Core Audio did not answer, or nothing was read yet. It is
/// never "no call": the automatic service update waits and a quiet call goes on, but no call starts on it.
enum MicrophoneReading: Sendable, Equatable {
    case free, use(MicrophoneUse), unknown
}

/// Quiet during calls, without timers or I/O: `step` takes the microphone, the setting and the clock on every change
/// and every tick, and returns what to do. fancurve holds the quiet state on a lease this renews; if the app dies
/// nobody renews it and fancurve puts everything back by itself.
struct CallQuiet: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case idle
        /// A call started and the question is open.
        case asking
        /// "Not Now" or "End Now": nothing more for this call.
        case declined
        case quiet
    }
    enum Effect: Sendable, Equatable {
        /// Post the notification that asks.
        case ask(app: String?)
        /// Take the notification back: answered, or the call is over.
        case withdraw
        /// A command for fancurve.
        case send(String)
    }

    /// A call is over once the microphone has been free this long: a short drop doesn't flip everything.
    static let grace: TimeInterval = 15
    /// How long fancurve stays quiet without hearing from the app.
    static let lease = 150
    static let renewEvery: TimeInterval = 60

    private(set) var phase = Phase.idle
    /// Who was using the microphone when the call started.
    private(set) var app: String?
    private var freeSince: TimeInterval?
    private var renewAt: TimeInterval = 0

    /// `available`: fancurve is running and knows `quiet`. `now` in seconds, from a clock that also counts sleep.
    /// `unknown`: the microphone could not be read, which keeps a call going and its quiet renewed, and starts none.
    mutating func step(use: MicrophoneUse?, unknown: Bool = false, setting: CallSetting, available: Bool, now: TimeInterval) -> [Effect] {
        let busy = use != nil || unknown
        if busy { freeSince = nil } else if phase != .idle, freeSince == nil { freeSince = now }
        let over = freeSince.map { now - $0 >= Self.grace } ?? false
        var effects: [Effect] = []
        switch phase {
        case .idle:
            guard let use, setting != .off, available else { break }
            app = use.app
            if setting == .always {
                effects += start(now)
            } else {
                phase = .asking
                effects.append(.ask(app: use.app))
            }
        case .asking:
            if over || setting == .off {
                phase = .idle
                effects.append(.withdraw)
            } else if setting == .always {
                effects.append(.withdraw)
                effects += start(now)
            }
        case .declined:
            if over { phase = .idle }
        case .quiet:
            if over || setting == .off {
                phase = .idle
                effects.append(.send(DaemonClient.quietOff))
            } else if busy, now >= renewAt {
                // Not during a drop: after a long sleep the call is probably gone, and fancurve has already let go.
                renewAt = now + Self.renewEvery
                effects.append(.send(DaemonClient.quiet(seconds: Self.lease)))
            }
        }
        if phase == .idle {
            freeSince = nil
            app = nil
        }
        return effects
    }

    /// "Quiet Fans" or "Not Now", from the notification or the card.
    mutating func answer(quiet: Bool, now: TimeInterval) -> [Effect] {
        guard phase == .asking else { return [] }
        if quiet { return [.withdraw] + start(now) }
        phase = .declined
        return [.withdraw]
    }

    /// "End Now". Sent even when this app didn't start the quiet: after a restart fancurve may still hold the old one.
    mutating func endNow() -> [Effect] {
        let asked = phase == .asking
        if phase != .idle { phase = .declined }
        return (asked ? [.withdraw] : []) + [.send(DaemonClient.quietOff)]
    }

    private mutating func start(_ now: TimeInterval) -> [Effect] {
        phase = .quiet
        renewAt = now + Self.renewEvery
        return [.send(DaemonClient.quiet(seconds: Self.lease))]
    }
}

/// What tells the app that a call started or ended.
@MainActor
protocol CallDetecting: AnyObject {
    /// Starts watching; `onChange` gets every change, and the state at the start.
    func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void)
    /// Reads the state again, in case a change went unannounced.
    func refresh()
}

/// Feeds `CallQuiet` from the detector and the clock and carries out what it returns.
@MainActor
final class CallController {
    private(set) var machine = CallQuiet()
    /// Unknown until the detector's first reading.
    private(set) var reading = MicrophoneReading.unknown
    var setting: CallSetting {
        didSet { if setting != oldValue { step() } }
    }
    /// Called after every step that could have changed what the panel shows.
    var onChange: (() -> Void)?

    private let detector: any CallDetecting
    private let clock: () -> TimeInterval
    private let perform: (CallQuiet.Effect) -> Void
    private var available = false
    private var refreshedAt = -Double.infinity
    private var started = false

    /// Seconds between two `refresh` of the detector: its listeners come first.
    static let refreshEvery: TimeInterval = 5

    init(
        detector: any CallDetecting, setting: CallSetting, clock: @escaping () -> TimeInterval,
        perform: @escaping (CallQuiet.Effect) -> Void
    ) {
        self.detector = detector
        self.setting = setting
        self.clock = clock
        self.perform = perform
    }

    func start() {
        guard !started else { return }
        started = true
        detector.start { [weak self] reading in
            self?.reading = reading
            self?.step()
        }
    }

    /// From the app's own tick: `available` says whether fancurve is there and knows `quiet`.
    func tick(available: Bool) {
        self.available = available
        if clock() - refreshedAt >= Self.refreshEvery {
            refreshedAt = clock()
            detector.refresh()
        }
        step()
    }

    func answer(quiet: Bool) { run(machine.answer(quiet: quiet, now: clock())) }
    func endNow() { run(machine.endNow()) }

    /// The question over the panel, while it is open.
    var card: CallCard? { machine.phase == .asking ? CallCard(app: machine.app) : nil }

    private func step() {
        var use: MicrophoneUse?
        if case .use(let found) = reading { use = found }
        run(machine.step(use: use, unknown: reading == .unknown, setting: setting, available: available, now: clock()))
    }

    private func run(_ effects: [CallQuiet.Effect]) {
        let before = machine.phase
        effects.forEach(perform)
        if !effects.isEmpty || machine.phase != before { onChange?() }
    }
}

/// The question at the top of the panel while a call waits for an answer.
struct CallCard: Sendable, Equatable {
    var app: String?

    var title: String {
        app.map { String(localized: "\($0) is using the microphone") } ?? String(localized: "An app is using the microphone")
    }
    static var question: String { String(localized: "Quiet the fans until the call ends?") }
    static var accept: String { String(localized: "Quiet Fans") }
    static var decline: String { String(localized: "Not Now", comment: "Leave the fans as they are for this call") }
}

/// The browsers and call apps whose microphone use counts as a call, by bundle identifier.
enum CallApps {
    /// A bundle matches an entry when it is that identifier or starts with it and a dot: Chrome's audio runs in
    /// com.google.Chrome.helper, its installed web apps are com.google.Chrome.app.<id>.
    static let known: [(bundle: String, name: String)] = [
        ("com.google.Chrome", "Google Chrome"),
        ("com.apple.Safari", "Safari"),
        // Safari records in WebKit's GPU process, and so does any other app that shows a web page.
        ("com.apple.WebKit.GPU", "Safari"),
        ("company.thebrowser.Browser", "Arc"),
        ("org.mozilla.firefox", "Firefox"),
        ("org.mozilla.plugincontainer", "Firefox"),
        ("com.microsoft.edgemac", "Microsoft Edge"),
        ("com.brave.Browser", "Brave"),
        ("us.zoom", "Zoom"),
        ("com.apple.FaceTime", "FaceTime"),
        // FaceTime's audio runs in avconferenced.
        ("com.apple.avconferenced", "FaceTime"),
        ("com.microsoft.teams", "Microsoft Teams"),
        ("com.microsoft.teams2", "Microsoft Teams"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.hnc.Discord", "Discord"),
        ("Cisco-Systems.Spark", "Webex"),
        ("com.webex.meetingmanager", "Webex"),
        ("com.cisco.webexmeetingsapp", "Webex"),
        ("net.whatsapp.WhatsApp", "WhatsApp"),
    ]

    static func name(forBundle bundle: String) -> String? {
        known.first { bundle == $0.bundle || bundle.hasPrefix($0.bundle + ".") }?.name
    }
}
