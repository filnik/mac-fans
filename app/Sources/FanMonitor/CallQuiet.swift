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
        /// "Not Now" or "End Now": nothing more for this call, unless Quiet Fans is turned on by hand.
        case declined
        /// Quiet for this call: it ends with the call.
        case quiet
        /// Still quiet, and the question "the call seems over" is open.
        case confirming
        /// Quiet until it is turned off: Stay Quiet, or Quiet Fans turned on by hand without a call.
        case held
    }
    enum Effect: Sendable, Equatable {
        /// Post the notification that asks.
        case ask(app: String?)
        /// Post the question at the end of a call.
        case confirm
        /// Take either question back: answered, or it no longer applies.
        case withdraw
        /// A command for fancurve.
        case send(String)
    }

    enum Reason: Sendable, Equatable {
        /// The microphone was free past the grace, but fancurve is not running, no longer reports quiet, or its lease ran out.
        case serviceGone, notReported, leaseOver
        /// The question at the end of a call: the microphone came back, a new call started as it ran out, nobody answered.
        case sameCall, newCall, noAnswer
    }

    /// A call is over once the microphone has been free this long: a short drop doesn't flip everything.
    static let grace: TimeInterval = 15
    /// How long the question at the end of a call waits for an answer before everything goes back.
    static let confirmFor: TimeInterval = 10
    /// How long fancurve stays quiet without hearing from the app.
    static let lease = 150
    static let renewEvery: TimeInterval = 60
    /// The lease while the question at the end of a call is open: an app that dies then lets go within this, not within `lease`.
    static let confirmLease = 30

    private(set) var phase = Phase.idle
    /// Who was using the microphone when the call started.
    private(set) var app: String?
    private var freeSince: TimeInterval?
    private var renewAt: TimeInterval = 0
    /// When the lease fancurve was last given runs out: after that it has put everything back by itself.
    private var leaseEnd: TimeInterval = 0
    /// When the unanswered question at the end of a call goes back to normal.
    private(set) var confirmUntil: TimeInterval?
    /// The microphone was in use, or could not be read, at the last step.
    private var busy = false
    /// Why the last `step` ended or moved the quiet, where the phases alone don't say (see `CallLog`).
    private(set) var reason: Reason?
    /// The quiet was turned on with Quiet Fans during a call: During calls governs a quiet started for a call, not this one.
    private var byHand = false

    /// The fans are quiet as far as this app knows.
    var isQuiet: Bool { phase == .quiet || phase == .confirming || phase == .held }

    /// When a step is due even without a tick: the end of the grace while quiet, the end of the question.
    var deadline: TimeInterval? {
        switch phase {
        case .quiet: freeSince.map { $0 + Self.grace }
        case .confirming: confirmUntil
        default: nil
        }
    }

    /// `available`: fancurve is running and knows `quiet`; `reported`: it says quiet is on (true when not known: a
    /// quiet fancurve dropped by itself, after a restart for one, is not asked about). `now` in seconds, from a clock that also counts sleep.
    /// `unknown`: the microphone could not be read, which keeps a call going and its quiet renewed, and starts none.
    mutating func step(use: MicrophoneUse?, unknown: Bool = false, setting: CallSetting, available: Bool, reported: Bool = true, now: TimeInterval) -> [Effect] {
        reason = nil
        let busy = use != nil || unknown
        self.busy = busy
        // Measured before a busy reading clears it: a free spell no tick fell into still counts.
        let freeFor = freeSince.map { now - $0 } ?? 0
        if busy { freeSince = nil } else if phase != .idle, freeSince == nil { freeSince = now }
        let over = freeFor >= Self.grace
        var effects: [Effect] = []
        switch phase {
        case .idle:
            break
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
            // A question no step was there to ask would have run out already: after a sleep, for one.
            let lapsed = freeFor >= Self.grace + Self.confirmFor
            let gone: Reason? = !over || busy ? nil : !available ? .serviceGone : !reported ? .notReported : now >= leaseEnd ? .leaseOver : nil
            if lapsed, use != nil, setting == .always, available {
                // A new call that starts quiet at once: one renewal, not an end followed by a start.
                byHand = false
                app = use?.app
                effects += renew(now, force: true)
            } else if (setting == .off && !byHand) || lapsed || gone != nil {
                // The last case: a sleep outlasted the lease, fancurve is gone or no longer reports quiet (it has put
                // everything back), so there is nothing left to ask about, and asking would start a new quiet.
                reason = gone
                phase = .idle
                effects.append(.send(DaemonClient.quietOff))
            } else if over, !busy {
                phase = .confirming
                confirmUntil = now + Self.confirmFor
                // A short lease for the question: an app that dies now ends quiet within it, not within `lease`.
                effects += [.confirm, lease(Self.confirmLease, now)]
            } else if busy {
                // Not during a drop: after a long sleep the call is probably gone, and fancurve has already let go.
                effects += renew(now)
            }
        case .confirming:
            let timedOut = now >= confirmUntil ?? now
            if timedOut, !(setting == .off && !byHand), use != nil, setting == .always, available {
                // The question ran out in the step in which a new call starts quiet: one renewal, not an end and a start.
                phase = .quiet
                confirmUntil = nil
                byHand = false
                app = use?.app
                reason = .newCall
                effects.append(.withdraw)
                effects += renew(now, force: true)
            } else if (setting == .off && !byHand) || timedOut {
                reason = .noAnswer
                phase = .idle
                effects += [.withdraw, .send(DaemonClient.quietOff)]
            } else if busy {
                // The microphone is back within the question's time: the same call goes on.
                phase = .quiet
                confirmUntil = nil
                reason = .sameCall
                effects.append(.withdraw)
                effects += renew(now, force: true)
            }
        case .held:
            effects += renew(now)
        }
        if phase == .idle {
            clear()
            effects += begin(use, setting: setting, available: available, now: now)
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

    /// "Stay Quiet" or "Back to Normal", on the question at the end of a call.
    mutating func answerEnd(stay: Bool, now: TimeInterval) -> [Effect] {
        guard phase == .confirming else { return [] }
        if stay {
            phase = .held
            confirmUntil = nil
            renewAt = now + Self.renewEvery
            return [.withdraw, lease(Self.lease, now)]
        }
        phase = .idle
        clear()
        return [.withdraw, .send(DaemonClient.quietOff)]
    }

    /// Quiet Fans turned on by hand: during a call that During calls covers it ends with the call, otherwise it lasts
    /// until it is turned off.
    mutating func quietNow(use: MicrophoneUse?, unknown: Bool = false, setting: CallSetting, available: Bool, now: TimeInterval) -> [Effect] {
        guard available, !isQuiet else { return [] }
        let withdrawn: [Effect] = phase == .asking ? [.withdraw] : []
        busy = use != nil || unknown
        confirmUntil = nil
        if let use, setting != .off {
            if phase == .idle { app = use.app }
            freeSince = nil
            return withdrawn + start(now, byHand: true)
        }
        phase = .held
        renewAt = now + Self.renewEvery
        return withdrawn + [lease(Self.lease, now)]
    }

    /// "End Now", or Quiet Fans turned off. Sent even when this app didn't start the quiet: after a restart fancurve may
    /// still hold the old one.
    mutating func endNow() -> [Effect] {
        let asked = phase == .asking || phase == .confirming
        switch phase {
        case .idle: break
        // No call is left to decline: the next use of the microphone is a new call.
        case .confirming: phase = .idle
        case .held where !busy: phase = .idle
        default: phase = .declined
        }
        if phase == .idle { clear() }
        return (asked ? [.withdraw] : []) + [.send(DaemonClient.quietOff)]
    }

    private mutating func clear() {
        freeSince = nil
        app = nil
        confirmUntil = nil
        byHand = false
    }

    /// A call that starts while nothing is going on.
    private mutating func begin(_ use: MicrophoneUse?, setting: CallSetting, available: Bool, now: TimeInterval) -> [Effect] {
        guard let use, setting != .off, available else { return [] }
        app = use.app
        if setting == .always { return start(now) }
        phase = .asking
        return [.ask(app: use.app)]
    }

    /// `force`: back on the normal lease at once, after the short one of the question.
    private mutating func renew(_ now: TimeInterval, force: Bool = false) -> [Effect] {
        guard force || now >= renewAt else { return [] }
        renewAt = now + Self.renewEvery
        return [lease(Self.lease, now)]
    }

    private mutating func start(_ now: TimeInterval, byHand: Bool = false) -> [Effect] {
        self.byHand = byHand
        phase = .quiet
        renewAt = now + Self.renewEvery
        return [lease(Self.lease, now)]
    }

    /// The command that gives fancurve `seconds` from `now`.
    private mutating func lease(_ seconds: Int, _ now: TimeInterval) -> Effect {
        leaseEnd = now + TimeInterval(seconds)
        return .send(DaemonClient.quiet(seconds: seconds))
    }

    /// After a relaunch: the app held the quiet until it was turned off, and fancurve still reports it.
    mutating func resume(now: TimeInterval) -> [Effect] {
        guard phase == .idle else { return [] }
        phase = .held
        renewAt = now + Self.renewEvery
        return [lease(Self.lease, now)]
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
    /// The detector has given its first reading.
    private(set) var firstReading = false
    var setting: CallSetting {
        didSet { if setting != oldValue { step(.setting) } }
    }
    /// Called after every step that could have changed what the panel shows.
    var onChange: (() -> Void)?
    /// When the pending wake-up steps the machine: the end of the grace, or of the question at the end of a call.
    private(set) var alarmAt: TimeInterval?

    private let detector: any CallDetecting
    private let clock: () -> TimeInterval
    private let perform: (CallQuiet.Effect) -> Void
    private let sleep: @Sendable (TimeInterval) async -> Void
    private var available = false
    private var reported = true
    private var refreshedAt = -Double.infinity
    private var started = false
    private var alarm: Task<Void, Never>?
    /// The saved held quiet is still to be checked against what fancurve reports (the first tick that can say).
    private var resuming: Bool
    /// Saves whether the quiet is held until it is turned off, so that a relaunch can go on renewing it.
    private let persistHeld: (Bool) -> Void

    /// Seconds between two `refresh` of the detector: its listeners come first.
    static let refreshEvery: TimeInterval = 5

    init(
        detector: any CallDetecting, setting: CallSetting, clock: @escaping () -> TimeInterval,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0), tolerance: .milliseconds(100)) },
        heldBefore: Bool = false, persistHeld: @escaping (Bool) -> Void = { _ in },
        perform: @escaping (CallQuiet.Effect) -> Void
    ) {
        resuming = heldBefore
        self.persistHeld = persistHeld
        self.detector = detector
        self.setting = setting
        self.clock = clock
        self.sleep = sleep
        self.perform = perform
    }

    func start() {
        guard !started else { return }
        started = true
        detector.start { [weak self] reading in
            self?.firstReading = true
            self?.reading = reading
            self?.step(.microphone)
        }
    }

    /// From the app's own tick: `available` says whether fancurve is there and knows `quiet`, `reported` whether it
    /// says quiet is on.
    func tick(available: Bool, reported: Bool = true) {
        self.available = available
        self.reported = reported
        if resuming, available {
            resuming = false
            // A held quiet the last run left: still on in fancurve, it goes on being renewed; otherwise it is forgotten.
            if reported {
                let now = clock()
                run(.resume) { $0.resume(now: now) }
            } else {
                persistHeld(false)
            }
        }
        if clock() - refreshedAt >= Self.refreshEvery {
            refreshedAt = clock()
            detector.refresh()
        }
        step(.clock)
    }

    func answer(quiet: Bool) {
        let now = clock()
        run(.answer(quiet: quiet)) { $0.answer(quiet: quiet, now: now) }
    }

    /// "Stay Quiet" or "Back to Normal".
    func answerEnd(stay: Bool) {
        let now = clock()
        run(.stay(stay)) { $0.answerEnd(stay: stay, now: now) }
    }

    func endNow() { run(.endNow) { $0.endNow() } }

    /// Quiet Fans, the switch under By hand. Off is End Now.
    func setQuiet(_ on: Bool) {
        guard on else { return run(.control(on: false)) { $0.endNow() } }
        let use = use
        let (unknown, setting, available, now) = (reading == .unknown, setting, available, clock())
        run(.control(on: true), use: use) { $0.quietNow(use: use, unknown: unknown, setting: setting, available: available, now: now) }
    }

    /// The question over the panel, while it is open: at the start of a call, or at its end with the seconds left.
    var card: CallCard? {
        switch machine.phase {
        case .asking: CallCard(app: machine.app)
        case .confirming:
            CallCard(app: machine.app, endsIn: max(0, Int(((machine.confirmUntil ?? 0) - clock()).rounded(.up))))
        default: nil
        }
    }

    private var use: MicrophoneUse? {
        if case .use(let found) = reading { return found }
        return nil
    }

    private func step(_ cause: CallLog.Cause) {
        let use = use
        let (unknown, setting, available, reported, now) = (reading == .unknown, setting, available, reported, clock())
        run(cause, use: use) { $0.step(use: use, unknown: unknown, setting: setting, available: available, reported: reported, now: now) }
    }

    private func run(_ cause: CallLog.Cause, use: MicrophoneUse? = nil, _ change: (inout CallQuiet) -> [CallQuiet.Effect]) {
        let before = machine.phase
        let effects = change(&machine)
        for line in CallLog.lines(effects, from: before, to: machine.phase, cause: cause, setting: setting, use: use, reason: machine.reason) {
            if line.routine {
                AppLog.calls.info("\(line.text, privacy: .public)")
            } else {
                AppLog.calls.notice("\(line.text, privacy: .public)")
            }
        }
        effects.forEach(perform)
        if (machine.phase == .held) != (before == .held) { persistHeld(machine.phase == .held) }
        schedule()
        if !effects.isEmpty || machine.phase != before { onChange?() }
    }

    /// One wake-up at a time, so the question and its timeout come on time with the panel closed (ticks 5 s apart).
    private func schedule() {
        let at = machine.deadline
        guard at != alarmAt else { return }
        alarm?.cancel()
        alarmAt = at
        guard let at else {
            alarm = nil
            return
        }
        let delay = max(0, at - clock())
        alarm = Task { [weak self, sleep] in
            await sleep(delay)
            guard !Task.isCancelled, let self else { return }
            alarmAt = nil
            step(.clock)
        }
    }
}

/// The calls category of the log: what the app did about a call, and why. App names come from `CallApps`, a fixed
/// list; nothing else about the call is logged.
enum CallLog {
    /// What made the controller step: a new microphone reading, its clock, a change of During calls, an answer to
    /// either question, End Now, the Quiet Fans switch, a relaunch that finds the held quiet still on.
    enum Cause: Sendable, Equatable { case microphone, clock, setting, answer(quiet: Bool), stay(Bool), endNow, control(on: Bool), resume }

    struct Line: Sendable, Equatable {
        var text: String
        /// A renewal, once a minute through a call: at the info level, which macOS keeps only for a short while.
        var routine = false
    }

    static let over = "the microphone has been free for \(Int(CallQuiet.grace)) s"

    static func text(_ reason: CallQuiet.Reason) -> String {
        switch reason {
        case .serviceGone: "the microphone has been free for \(Int(CallQuiet.grace)) s and the fan service is gone"
        case .notReported: "the microphone has been free for \(Int(CallQuiet.grace)) s and the fan service no longer reports quiet"
        case .leaseOver: "the microphone has been free for \(Int(CallQuiet.grace)) s and the lease ran out"
        case .sameCall: "the microphone is in use again, the same call goes on"
        case .newCall: "a new call started as the question ran out, During calls is Always"
        case .noAnswer: "no answer in \(Int(CallQuiet.confirmFor)) s"
        }
    }

    static func lines(
        _ effects: [CallQuiet.Effect], from before: CallQuiet.Phase, to after: CallQuiet.Phase, cause: Cause,
        setting: CallSetting, use: MicrophoneUse? = nil, reason: CallQuiet.Reason? = nil
    ) -> [Line] {
        let why = switch cause {
        case .endNow: "End Now"
        case .setting: "During calls set to \(setting.rawValue.capitalized)"
        case .answer(let quiet): quiet ? "Quiet Fans answered" : "Not Now answered"
        case .stay(let stay): stay ? "Stay Quiet answered" : "Back to Normal answered"
        case .control(let on): on ? "Quiet Fans turned on" : "Quiet Fans turned off"
        case .resume: "the quiet held until turned off is still on"
        case .microphone, .clock:
            reason.map(text) ?? (before != .confirming ? over : after == .quiet ? text(.sameCall) : text(.noAnswer))
        }
        var lines: [Line] = []
        if before == .declined, after != .declined, cause != .control(on: true) {
            lines.append(Line(text: "call over: \(over)"))
        }
        var ended = false
        for effect in effects {
            switch effect {
            case .ask(let app):
                lines.append(Line(text: "call: \(app ?? "an app") is using the microphone: asking whether to quiet the fans"))
            case .confirm:
                lines.append(Line(text: "call seems over: \(over): asking whether to stay quiet, back to normal in \(Int(CallQuiet.confirmFor)) s without an answer"))
            case .withdraw:
                if case .answer = cause { break }
                if case .stay = cause { break }
                lines.append(Line(text: "question withdrawn: \(why)"))
            case .send(let command) where command == DaemonClient.quietOff:
                ended = true
                lines.append(Line(text: "quiet ended: \(why)"))
            case .send(let command) where command == DaemonClient.quiet(seconds: CallQuiet.confirmLease):
                lines.append(Line(text: "quiet lease shortened to \(CallQuiet.confirmLease) s while the question is open"))
            case .send where cause == .resume:
                lines.append(Line(text: "quiet asked for \(CallQuiet.lease) s: the app started again, \(why)"))
            case .send where cause == .stay(true):
                lines.append(Line(text: "quiet asked for \(CallQuiet.lease) s: Stay Quiet answered, until turned off"))
            case .send where cause == .control(on: true):
                let until = after == .held ? "until turned off" : "until the call ends"
                lines.append(Line(text: "quiet asked for \(CallQuiet.lease) s: Quiet Fans turned on, \(until)"))
            case .send where !ended && (before == .quiet || before == .confirming || before == .held):
                lines.append(Line(text: "quiet renewed for \(CallQuiet.lease) s", routine: true))
            case .send:
                let reason = cause == .answer(quiet: true) ? "Quiet Fans answered" : "During calls is Always"
                lines.append(Line(text: "quiet asked for \(CallQuiet.lease) s: \(reason)"))
            }
        }
        if cause == .answer(quiet: false), after == .declined {
            lines.append(Line(text: "answer: Not Now, the fans stay as they are for this call"))
        }
        // With During calls on, only a service that cannot take `quiet` leaves a new call without a question.
        if cause == .microphone, before == .idle, after == .idle, effects.isEmpty, let use {
            let app = use.app ?? "an app"
            lines.append(Line(text: setting == .off
                ? "call: \(app) is using the microphone: nothing to do, During calls is Off"
                : "call: \(app) is using the microphone: nothing to do, the fan service is not running or cannot quiet the fans"))
        }
        return lines
    }
}

/// A question over the top of the panel: at the start of a call, whether to quiet the fans; at its end, whether to
/// stay quiet, with the seconds left before everything goes back.
struct CallCard: Sendable, Equatable {
    var app: String?
    /// The question at the end of a call, and the seconds it has left; nil at the start of a call.
    var endsIn: Int?

    var title: String {
        if endsIn != nil { return Self.endTitle }
        return app.map { String(localized: "\($0) is using the microphone") } ?? String(localized: "An app is using the microphone")
    }
    var detail: String { endsIn.map(Self.backToNormal) ?? Self.question }
    var primary: String { endsIn == nil ? Self.accept : Self.stay }
    var secondary: String { endsIn == nil ? Self.decline : Self.normal }

    static var question: String { String(localized: "Quiet the fans until the call ends?") }
    static var accept: String { String(localized: "Quiet Fans") }
    static var decline: String { String(localized: "Not Now", comment: "Leave the fans as they are for this call") }
    static var endTitle: String { String(localized: "The call seems over", comment: "The microphone has been free for a while") }
    static func backToNormal(in seconds: Int) -> String {
        String(localized: "Fans and energy mode go back to normal in \(seconds) s.", comment: "Unless Stay Quiet is chosen")
    }
    static var stay: String { String(localized: "Stay Quiet", comment: "Keep the fans quiet after the call, until turned off") }
    static var normal: String { String(localized: "Back to Normal", comment: "Give the fans and the energy mode back now that the call is over") }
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

    static func name(forBundle bundle: String) -> String? { entry(forBundle: bundle)?.name }

    /// The entry `bundle` matches: its identifier in this list, never the whole one Core Audio gave (a web app's id).
    static func entry(forBundle bundle: String) -> (bundle: String, name: String)? {
        known.first { bundle == $0.bundle || bundle.hasPrefix($0.bundle + ".") }
    }
}
