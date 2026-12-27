import AppKit
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import IOKit.ps

/// "Keep the Mac awake", the app's own: a user assertion that stops idle sleep, with a time, a few limits and nothing
/// that talks to fancurve. powerd releases the assertion if the app dies, and it does not hold a closed lid awake.
/// The rules are pure (`decide`); the controller turns them into assertions on the events the backend reports.
enum KeepAwake {
    /// The symbol for keeping awake: the cup, on the Overview line and in the menu bar.
    static let cup = "cup.and.saucer"

    /// How long: `untilOff` lasts across a restart of the app and of the Mac, a duration only until its date.
    enum Choice: String, CaseIterable, Sendable {
        case off, m15 = "15m", h1 = "1h", h2 = "2h", untilOff

        var duration: TimeInterval? {
            switch self {
            case .off, .untilOff: nil
            case .m15: 15 * 60
            case .h1: 3600
            case .h2: 7200
            }
        }

        static let menu: [Choice] = [.off, .m15, .h1, .h2, .untilOff]
    }

    /// The limits; they are preferences and are kept whatever the choice. `floor` is the battery percent at or below
    /// which Keep awake pauses on battery; 0 is Off.
    struct Options: Equatable, Sendable {
        var onlyLocked = false
        var display = false
        var userOnScreen = true
        var floor = 20

        static let floors = [0, 10, 20, 30, 50]
        static let defaultFloor = 20
    }

    enum Setting: Sendable, Equatable {
        case onlyLocked(Bool), display(Bool), userOnScreen(Bool), floor(Int)
    }

    enum Pause: Sendable, Equatable { case battery, session, safeguard }

    enum State: Sendable, Equatable {
        case off
        /// Holding the Mac awake.
        case on
        /// "Only while the screen is locked", and it is not locked.
        case waiting
        case paused(Pause)
    }

    /// What the limits are judged on, read from the Mac at each event.
    struct Reading: Sendable, Equatable {
        var locked = false
        /// This user's session is the one on the screen.
        var onScreen = true
        var onBattery = false
        var percent: Int?
    }

    struct Decision: Sendable, Equatable {
        var state = State.off
        var system: Bool { state == .on }
        var display = false
    }

    /// The state machine: no clock, no Mac, only its arguments.
    static func decide(choice: Choice, expires: Date?, now: Date, reading: Reading, options: Options) -> Decision {
        guard choice != .off else { return Decision() }
        if let expires, now >= expires { return Decision() }
        if options.userOnScreen, !reading.onScreen { return Decision(state: .paused(.session)) }
        if options.floor > 0, reading.onBattery, let percent = reading.percent, percent <= options.floor {
            return Decision(state: .paused(.battery))
        }
        if options.onlyLocked, !reading.locked { return Decision(state: .waiting) }
        return Decision(state: .on, display: options.display && !options.onlyLocked)
    }

    /// What the panel and the menu bar are shown.
    struct Snapshot: Sendable, Equatable {
        var choice = Choice.off
        var state = State.off
        var expires: Date?
        var options = Options()
        /// false on a desktop: the battery rows and sentences are left out.
        var hasBattery = true
        var lidArmed = false
        var lidSleeps = true

        var isOn: Bool { state == .on }
    }

    /// The Mac's side, so that tests and previews never take a real assertion.
    @MainActor
    protocol Backend: AnyObject {
        var hasBattery: Bool { get }
        func read() -> Reading
        /// Starts reporting events (lock, unlock, session, power source); `changed` runs on the main actor.
        func start(changed: @escaping @MainActor () -> Void)
        /// Removes every observer and run-loop source.
        func stop()
        /// Holds exactly these assertions, releasing the others.
        func hold(system: Bool, display: Bool)
        /// One timer at `date`, replacing any other; nil cancels it.
        func arm(at date: Date?)
    }

    /// The preferences it keeps: six values of fixed size, written only when the user changes one, so nothing grows.
    enum Keys {
        static let choice = "keepAwakeChoice"
        static let expires = "keepAwakeExpires"
        static let onlyLocked = "keepAwakeOnlyLocked"
        static let display = "keepAwakeDisplay"
        static let userOnScreen = "keepAwakeUserOnScreen"
        static let floor = "keepAwakeFloor"
    }

    @MainActor
    final class Controller {
        private(set) var choice = Choice.off
        private(set) var expires: Date?
        private(set) var options = Options()
        private(set) var decision = Decision()
        private(set) var hasBattery: Bool
        /// Called when what the panel shows has changed.
        var onChange: (@MainActor () -> Void)?

        private let backend: any Backend
        private let defaults: UserDefaults
        private let now: () -> Date
        private var watching = false
        private var lidInhibited = false
        private var restored = false
        private var told: Snapshot?

        init(backend: any Backend, defaults: UserDefaults = .standard, now: @escaping () -> Date = { .now }) {
            self.backend = backend
            self.defaults = defaults
            self.now = now
            hasBattery = backend.hasBattery
            options = Self.options(in: defaults)
        }

        var snapshot: Snapshot {
            Snapshot(choice: choice, state: decision.state, expires: expires, options: options, hasBattery: hasBattery)
        }

        /// At launch, once: "Until I turn it off" goes on with its saved limits; a duration goes on for what is left of it,
        /// never more than it was, so a clock set back does not lengthen it; anything else is Off.
        func restore() {
            guard !restored else { return }
            restored = true
            let saved = defaults.string(forKey: Keys.choice).flatMap(Choice.init(rawValue:)) ?? .off
            let date = (defaults.object(forKey: Keys.expires) as? Double).map { Date(timeIntervalSince1970: $0) }
            let moment = now()
            switch saved {
            case .off: break
            case .untilOff:
                choice = .untilOff
            case .m15, .h1, .h2:
                if let date, date > moment, let duration = saved.duration {
                    choice = saved
                    expires = min(date, moment.addingTimeInterval(duration))
                }
            }
            if choice != saved || expires.map({ $0.timeIntervalSince1970 }) != date?.timeIntervalSince1970 { save() }
            if choice != .off { AppLog.awake.notice("restored \(self.choice.rawValue, privacy: .public)") }
            apply(force: true)
        }

        func choose(_ new: Choice) {
            choice = new
            expires = new.duration.map { now().addingTimeInterval($0) }
            save()
            AppLog.awake.notice("choice \(new.rawValue, privacy: .public)")
            apply(force: true)
        }

        func set(_ setting: Setting) {
            switch setting {
            case .onlyLocked(let on): options.onlyLocked = on
            case .display(let on): options.display = on
            case .userOnScreen(let on): options.userOnScreen = on
            case .floor(let percent): options.floor = Options.floors.contains(percent) ? percent : Options.defaultFloor
            }
            save()
            apply(force: true)
        }

        /// An event, or the Mac woke: the same rules on a fresh reading.
        func reevaluate() { apply(force: false) }

        /// The lid lease can reuse the session reading taken while changing the assertion.
        @discardableResult
        func inhibitForLid(_ inhibited: Bool) -> Bool? {
            guard inhibited != lidInhibited else { return nil }
            lidInhibited = inhibited
            return apply(force: false)
        }

        /// The app quits: every observer, timer and assertion goes; the choice stays saved for the next launch.
        func shutdown() {
            backend.arm(at: nil)
            backend.hold(system: false, display: false)
            backend.stop()
            watching = false
            decision = Decision()
        }

        @discardableResult
        private func apply(force: Bool) -> Bool? {
            var reading = Reading()
            let readsSession = choice != .off
            if readsSession {
                if !watching {
                    watching = true
                    backend.start { [weak self] in self?.reevaluate() }
                }
                reading = backend.read()
            }
            if choice != .off, let expires, now() >= expires {
                AppLog.awake.notice("ended: time is up")
                choice = .off
                self.expires = nil
                save()
            }
            decision = KeepAwake.decide(choice: choice, expires: expires, now: now(), reading: reading, options: options)
            if lidInhibited && choice != .off { decision = Decision(state: .paused(.safeguard)) }
            if choice == .off {
                backend.arm(at: nil)
                backend.hold(system: false, display: false)
                if watching {
                    backend.stop()
                    watching = false
                }
            } else {
                backend.hold(system: decision.system, display: decision.display)
                backend.arm(at: expires)
            }
            hasBattery = backend.hasBattery
            let snapshot = snapshot
            if force || told != snapshot {
                told = snapshot
                onChange?()
            }
            return readsSession ? reading.onScreen : nil
        }

        private func save() {
            defaults.set(choice.rawValue, forKey: Keys.choice)
            if let expires { defaults.set(expires.timeIntervalSince1970, forKey: Keys.expires) } else { defaults.removeObject(forKey: Keys.expires) }
            defaults.set(options.onlyLocked, forKey: Keys.onlyLocked)
            defaults.set(options.display, forKey: Keys.display)
            defaults.set(options.userOnScreen, forKey: Keys.userOnScreen)
            defaults.set(options.floor, forKey: Keys.floor)
        }

        static func options(in defaults: UserDefaults) -> Options {
            var options = Options()
            options.onlyLocked = defaults.bool(forKey: Keys.onlyLocked)
            options.display = defaults.bool(forKey: Keys.display)
            options.userOnScreen = defaults.object(forKey: Keys.userOnScreen) as? Bool ?? true
            let floor = defaults.object(forKey: Keys.floor) as? Int
            options.floor = floor.flatMap { Options.floors.contains($0) ? $0 : nil } ?? Options.defaultFloor
            return options
        }
    }
}

// MARK: Words

extension KeepAwake {
    /// The sentences of the Energy tab, the Overview line and the menu bar's label. The time is a clock time of day.
    enum Words {
        static func title(_ choice: Choice) -> String {
            switch choice {
            case .off: String(localized: "keepAwake.off", defaultValue: "Off", comment: "Keep awake: not on, as a choice in its menu")
            case .m15: String(localized: "15 minutes")
            case .h1: String(localized: "1 hour")
            case .h2: String(localized: "2 hours")
            case .untilOff: String(localized: "Until I turn it off")
            }
        }

        static func floor(_ percent: Int) -> String {
            percent == 0 ? title(.off) : String(localized: "\(percent)%", comment: "A battery percentage in a menu")
        }

        static func time(_ date: Date, _ calendar: Calendar = .current) -> String { Format.time(date, calendar) }

        /// "Keeping the Mac awake until 14:40", for the Overview line and VoiceOver.
        static func holding(_ snapshot: Snapshot, _ calendar: Calendar = .current) -> String {
            guard let until = snapshot.expires.map({ time($0, calendar) }) else { return String(localized: "Keeping the Mac awake") }
            return String(localized: "Keeping the Mac awake until \(until)", comment: "A time of day")
        }

        static func paused(floor: Int) -> String {
            String(localized: "Keep awake paused: battery at \(floor)% or less")
        }

        static var waiting: String { String(localized: "Will keep the Mac awake once you lock the screen.") }

        static var off: String { String(localized: "The Mac sleeps as usual, as set in System Settings › Battery.") }

        /// What the Mac does meanwhile: the display, the lid and the battery.
        static func detail(_ snapshot: Snapshot) -> String {
            let display = snapshot.options.display && !snapshot.options.onlyLocked
            guard snapshot.hasBattery else {
                return display ? String(localized: "The display stays on.") : String(localized: "The display can turn off.")
            }
            let lid: String? = snapshot.lidArmed
                ? String(localized: "Lid closed: awake on power.")
                : snapshot.lidSleeps ? String(localized: "With the lid closed, it sleeps.") : nil
            let sentences: [String?] = display
                ? [String(localized: "The display stays on, so on battery it drains faster."), lid]
                : [String(localized: "The display can turn off."), lid, String(localized: "It uses more battery.")]
            return sentences.compactMap { $0 }.joined(separator: " ")
        }

        /// The caption under the row while Keep awake is on, waiting or paused.
        static func caption(_ snapshot: Snapshot, _ calendar: Calendar = .current) -> String {
            let until = snapshot.expires.map { time($0, calendar) }
            switch snapshot.state {
            case .off: return snapshot.hasBattery ? off : String(localized: "The Mac sleeps as usual.")
            case .waiting: return waiting + " " + detail(snapshot)
            case .paused(.safeguard): return String(localized: "Keep awake paused by the lid safeguards.")
            case .paused(.battery) where snapshot.hasBattery:
                return until.map { String(localized: "It goes on again on power, until \($0).", comment: "A time of day") }
                    ?? String(localized: "It goes on again on power.")
            case .on, .paused(.session), .paused(.battery):
                let mine = snapshot.options.userOnScreen
                let lead: String? = switch (until, mine) {
                case (let until?, true): String(localized: "Until \(until), only while you’re the user on screen.", comment: "A time of day")
                case (let until?, false): String(localized: "Until \(until).", comment: "A time of day")
                case (nil, true): String(localized: "Only while you’re the user on screen.")
                case (nil, false): nil
                }
                return ([lead].compactMap { $0 } + [detail(snapshot)]).joined(separator: " ")
            }
        }
    }
}

// MARK: The Mac

extension KeepAwake {
    /// The internal battery as IOPowerSources describes it.
    struct Power: Sendable, Equatable {
        var hasBattery = false
        var onBattery = false
        var percent: Int?

        static func parse(_ descriptions: [[String: Any]]) -> Power {
            guard let battery = descriptions.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }) else { return Power() }
            var power = Power(hasBattery: true)
            power.onBattery = battery[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
            if let current = battery[kIOPSCurrentCapacityKey] as? Int, let maximum = battery[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                power.percent = min(100, max(0, Int((Double(current) * 100 / Double(maximum)).rounded())))
            }
            return power
        }

        static func current() -> Power {
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return Power() }
            return parse(list.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] })
        }
    }

    /// Whether the screen is locked and whether this user's session is on the screen, as the session says now.
    static func sessionNow() -> (locked: Bool, onScreen: Bool) {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return (false, true) }
        return (session["CGSSessionScreenIsLocked"] as? Bool ?? false, session["kCGSSessionOnConsoleKey"] as? Bool ?? true)
    }

    /// Receives the screen lock notifications of the distributed centre. Registered with `.deliverImmediately`: the
    /// block-based API coalesces them while the app is inactive, which a menu bar app nearly always is.
    final class LockListener: NSObject, @unchecked Sendable {
        weak var owner: Handles?

        @objc func locked(_ notification: Notification) {
            if Thread.isMainThread { owner?.fire() } else { DispatchQueue.main.async { [weak self] in self?.owner?.fire() } }
        }
    }

    /// What holds the Mac's resources: every observer, the run-loop source, the timer and the assertions. Whatever
    /// is left when it goes is removed in `deinit`. Used on the main thread only.
    final class Handles: @unchecked Sendable {
        static let assertionName = "Fan Monitor: Keep awake"

        var changed: (@MainActor () -> Void)?
        var locked = false
        var onScreen = true
        private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
        private(set) var listener: LockListener?
        private var source: CFRunLoopSource?
        private var timer: Timer?
        private var system = IOPMAssertionID(0)
        private var display = IOPMAssertionID(0)

        deinit { teardown(); release() }

        func fire() {
            MainActor.assumeIsolated { changed?() }
        }

        func start(_ changed: @escaping @MainActor () -> Void) {
            stop()
            self.changed = changed
            (locked, onScreen) = KeepAwake.sessionNow()
            func watch(_ center: NotificationCenter, _ name: String, _ body: @escaping @Sendable (Handles) -> Void) {
                let token = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    body(self)
                    fire()
                }
                observers.append((center, token))
            }
            // They only say that the session changed: `refresh()` reads what it is now.
            let listener = LockListener()
            listener.owner = self
            for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
                DistributedNotificationCenter.default().addObserver(
                    listener, selector: #selector(LockListener.locked(_:)), name: Notification.Name(name), object: nil,
                    suspensionBehavior: .deliverImmediately)
            }
            self.listener = listener
            let workspace = NSWorkspace.shared.notificationCenter
            watch(workspace, NSWorkspace.sessionDidResignActiveNotification.rawValue) { $0.onScreen = false }
            watch(workspace, NSWorkspace.sessionDidBecomeActiveNotification.rawValue) { $0.onScreen = true }
            let callback: IOPowerSourceCallbackType = { context in
                guard let context else { return }
                Unmanaged<Handles>.fromOpaque(context).takeUnretainedValue().fire()
            }
            if let created = IOPSNotificationCreateRunLoopSource(callback, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() {
                CFRunLoopAddSource(CFRunLoopGetMain(), created, .commonModes)
                source = created
            }
        }

        func stop() {
            teardown()
            changed = nil
        }

        /// What the session is now, whatever notification was or was not delivered.
        func refresh() { (locked, onScreen) = KeepAwake.sessionNow() }

        private func teardown() {
            for (center, token) in observers { center.removeObserver(token) }
            observers = []
            if let listener { DistributedNotificationCenter.default().removeObserver(listener) }
            listener = nil
            if let source {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFRunLoopSourceInvalidate(source)
            }
            source = nil
            timer?.invalidate()
            timer = nil
        }

        func arm(at date: Date?) {
            timer?.invalidate()
            timer = nil
            guard let date else { return }
            let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in self?.fire() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        func hold(system wantSystem: Bool, display wantDisplay: Bool) {
            Self.set(&system, type: kIOPMAssertionTypePreventUserIdleSystemSleep, on: wantSystem)
            Self.set(&display, type: kIOPMAssertionTypePreventUserIdleDisplaySleep, on: wantDisplay)
        }

        private func release() { hold(system: false, display: false) }

        private static func set(_ id: inout IOPMAssertionID, type: String, on: Bool) {
            if on, id == 0 {
                var created = IOPMAssertionID(0)
                let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), assertionName as CFString, &created)
                if result == kIOReturnSuccess { id = created } else { AppLog.awake.error("assertion refused: \(result, privacy: .public)") }
            } else if !on, id != 0 {
                IOPMAssertionRelease(id)
                id = 0
            }
        }

        var assertionsHeld: Int { (system == 0 ? 0 : 1) + (display == 0 ? 0 : 1) }
        var observing: Int { observers.count + (listener == nil ? 0 : 1) + (source == nil ? 0 : 1) + (timer == nil ? 0 : 1) }
    }

    /// The real Mac.
    @MainActor
    final class LiveBackend: Backend {
        let handles = Handles()

        var hasBattery: Bool { Power.current().hasBattery }

        func read() -> Reading {
            let power = Power.current()
            handles.refresh()
            return Reading(locked: handles.locked, onScreen: handles.onScreen, onBattery: power.onBattery, percent: power.percent)
        }

        func start(changed: @escaping @MainActor () -> Void) { handles.start(changed) }
        func stop() { handles.stop() }
        func hold(system: Bool, display: Bool) { handles.hold(system: system, display: display) }
        func arm(at date: Date?) { handles.arm(at: date) }
    }
}
