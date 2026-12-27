import AppKit
import Foundation
import IOKit
import IOKit.ps

/// The charger: what the Mac uses, what the charger gives, and whether that is enough. The app reads it from
/// AppleSmartBattery in the IORegistry, read-only and without root; fancurve records its own samples. The rules are pure
/// (`Tracker`, `state`, `Alert`); the controller turns them into a snapshot on the readings the backend gives, as
/// Keep awake does. The adapter's serial, manufacturer and model are never read into anything that lasts, logged or reported.
enum Charger {
    /// The plug: the Overview line and the menu bar.
    static let symbol = "powerplug.portrait"

    /// The sizes chargers come in, in watts.
    static let sizes = [30, 35, 45, 60, 65, 70, 96, 100, 140]

    /// What the IORegistry says, in watts; the battery's is signed, positive while it charges.
    struct Reading: Sendable, Equatable {
        var pluggedIn = false
        /// What the charger and the cable agreed on (`AdapterDetails.Watts`).
        var rated: Double?
        var powerIn = 0.0
        var load = 0.0
        var battery = 0.0
        var charging = false
        var fullyCharged = false
        /// `ChargerData.NotChargingReason` is not zero.
        var notCharging = false
        var percent: Int?
        var reason = Reason()
    }

    /// `ChargerData.NotChargingReason` as read, for the log alone. Always equal: it isn't shown, so it must not redraw.
    struct Reason: Sendable, Equatable {
        var raw: Int64?
        static func == (_: Self, _: Self) -> Bool { true }
    }

    enum Read: Sendable, Equatable {
        /// A Mac without AppleSmartBattery or without `PowerTelemetryData`: no card, no sign, no notification.
        case absent
        /// It has them, but the numbers cannot be read now.
        case unavailable
        case reading(Reading)
    }

    /// Worst first: a drain, then At the limit, then the rest.
    enum State: Sendable, Equatable {
        case absent, unavailable, onBattery, notEnough, atLimit
        /// Connected and giving nothing, with a charge too low for macOS to be holding it: a dead charger or cable.
        case noPower
        /// Connected and giving nothing at a charge where macOS does it on purpose, to bring the battery to its limit
        /// (Optimized Battery Charging). Not a warning.
        case usingBattery
        /// Charging stops by choice, for example held at 80%. Not a warning.
        case chargingPaused(percent: Int?)
        case full, good
    }

    /// What the windows of `Tracker` say, apart from the reading itself.
    struct Facts: Sendable, Equatable {
        var drain: Drain?
        var atLimit = false
    }

    /// Why the battery drains while plugged in, by what the charger gives.
    enum Drain: Sendable, Equatable {
        case notEnough, noPower, usingBattery

        var state: State {
            switch self {
            case .notEnough: .notEnough
            case .noPower: .noPower
            case .usingBattery: .usingBattery
            }
        }
    }

    /// At or under this the charger gives nothing: 0.12 to 0.16 W recorded while macOS ran a Mac on its battery. A Mac
    /// at rest can take as little from a working charger, so it means something only together with a drain.
    static let idleInput = 1.0
    /// macOS's charge limits start at 80%, and charging starts again once a Mac is more than 5% under its limit: one that
    /// drains further isn't held there on purpose. Eleven such drains recorded on one Mac all ended at 80 to 82%.
    static let holdFloor = 75

    static func idleDrain(percent: Int?) -> Drain {
        percent.map { $0 >= holdFloor } == true ? .usingBattery : .noPower
    }

    /// The state of one reading. A pure function of its arguments.
    static func state(_ read: Read, facts: Facts) -> State {
        switch read {
        case .absent: return .absent
        case .unavailable: return .unavailable
        case .reading(let reading):
            guard reading.pluggedIn else { return .onBattery }
            if let drain = facts.drain { return drain.state }
            if facts.atLimit { return .atLimit }
            if reading.fullyCharged || (reading.percent == 100 && !reading.charging) { return .full }
            if !reading.charging, reading.notCharging { return .chargingPaused(percent: reading.percent) }
            return .good
        }
    }

    /// The next standard size at or above the peak plus 10%; above the largest, the largest.
    static func advice(peak: Double) -> Int {
        let wanted = peak * 1.1
        return sizes.first { Double($0) >= wanted } ?? sizes[sizes.count - 1]
    }

    // MARK: The windows

    /// The windows the states need: 60 s of the battery's power, the charger's share of its rating, and 10 minutes of load.
    /// Everything it keeps has a cap (`sampleCap`, `peakCap`); it never grows with the time the Mac stays plugged in.
    struct Tracker: Sendable {
        static let window: TimeInterval = 60
        /// The average needs readings this far apart: one reading is no average.
        static let minimumSpan: TimeInterval = 20
        static let drain = -1.0
        /// A charger that gave nothing, came back and did so again within this has a bad contact. It is longer than the
        /// 20 s to see it and the 2 minutes to the notification.
        static let flapping: TimeInterval = 180
        /// A drain that ended this long ago belongs to the change: the battery carries the Mac until the charger takes over.
        static let lately: TimeInterval = 10
        static let nearLimit = 0.9
        static let peakSpan: TimeInterval = 600
        /// The readings of the 60 s window: every 2 s is 30; the power source's own events add a few.
        static let sampleCap = 120
        /// The loads of the last 10 minutes: every 2 s is 300.
        static let peakCap = 300

        typealias Sample = (time: Date, powerIn: Double, battery: Double)

        private(set) var samples: [Sample] = []
        private(set) var peaks: [(time: Date, load: Double)] = []
        private var highSince: Date?
        private var lastDrain: Date?
        private var undecidedSince: Date?
        /// The last reading with power while `.noPower` was shown or had just been.
        private var cameBack: Date?
        private(set) var drain: Drain?
        private var atLimit = false

        /// Unplugged: the windows start again. The peaks stay: they are the Mac's own load.
        mutating func unplug() {
            samples = []
            highSince = nil
            lastDrain = nil
            undecidedSince = nil
            cameBack = nil
            drain = nil
        }

        mutating func add(_ read: Read, at now: Date) -> Facts {
            guard case .reading(let reading) = read else {
                if read == .absent { unplug(); peaks = [] }
                return facts
            }
            record(load: reading.load, at: now)
            guard reading.pluggedIn else {
                unplug()
                return Facts()
            }
            samples.append((now, reading.powerIn, reading.battery))
            samples.removeAll { now.timeIntervalSince($0.time) >= Self.window }
            if samples.count > Self.sampleCap { samples.removeFirst(samples.count - Self.sampleCap) }
            // Alone in the window after a gap (a sleep): readings come at most 30 s apart, so nothing stands behind the old verdict.
            if samples.count == 1 {
                drain = nil
                lastDrain = nil
                undecidedSince = nil
                cameBack = nil
                highSince = nil
            }
            if reading.battery < Self.drain { lastDrain = now }
            judge(reading, at: now)
            if let rated = reading.rated, rated > 0, reading.powerIn >= rated * Self.nearLimit {
                highSince = highSince ?? now
            } else {
                highSince = nil
            }
            let held = highSince.map { now.timeIntervalSince($0) >= Self.window } ?? false
            atLimit = held && !Self.drains(samples) && drain == nil
            return facts
        }

        var facts: Facts { Facts(drain: drain, atLimit: atLimit) }

        /// A charger that starts or stops giving starts a new average: one across the change would show a drain together
        /// with some power, which is what a weak charger looks like. Until the new one is long enough the verdict stays.
        private mutating func judge(_ reading: Reading, at now: Date) {
            let idle = reading.powerIn <= Charger.idleInput
            let changed = samples.lastIndex { ($0.powerIn <= Charger.idleInput) != idle }
            var judged = changed.map { Array(samples[($0 + 1)...]) } ?? samples
            if Self.spans(judged) || !Self.drains(samples) {
                undecidedSince = nil
            } else {
                // A charger that keeps coming and going never settles: after a minute the whole window decides.
                undecidedSince = undecidedSince ?? now
                if let undecidedSince, now.timeIntervalSince(undecidedSince) >= Self.window { judged = samples }
            }
            guard Self.spans(judged) else {
                guard !idle, reading.battery >= Self.drain else { return }
                if drain == .usingBattery { drain = nil }
                if drain == .noPower {
                    // Believed at once, unless it is a bad contact: clearing that each time would never let 2 minutes pass.
                    if cameBack.map({ now.timeIntervalSince($0) >= Self.flapping }) ?? true { drain = nil }
                    cameBack = now
                }
                return
            }
            if Self.drains(judged) {
                if Self.mean(judged, \.powerIn) <= Charger.idleInput {
                    drain = Charger.idleDrain(percent: reading.percent)
                } else if drain != .notEnough {
                    let latest = judged.filter { now.timeIntervalSince($0.time) <= Self.lately }
                    drain = Self.mean(latest, \.battery) < Self.drain ? .notEnough : nil
                }
            } else if drain != .notEnough || now.timeIntervalSince(lastDrain ?? .distantPast) >= Self.window {
                drain = nil
            }
        }

        private static func mean(_ samples: [Sample], _ value: (Sample) -> Double) -> Double {
            samples.reduce(0) { $0 + value($1) } / Double(max(samples.count, 1))
        }

        /// Readings far enough apart for an average.
        private static func spans(_ samples: [Sample]) -> Bool {
            guard samples.count >= 2, let first = samples.first, let last = samples.last else { return false }
            return last.time.timeIntervalSince(first.time) >= minimumSpan
        }

        /// More than 1 W out of the battery on average.
        private static func drains(_ samples: [Sample]) -> Bool {
            spans(samples) && mean(samples) { $0.battery } < drain
        }

        private mutating func record(load: Double, at now: Date) {
            peaks.append((now, load))
            peaks.removeAll { now.timeIntervalSince($0.time) >= Self.peakSpan }
            if peaks.count > Self.peakCap { peaks.removeFirst(peaks.count - Self.peakCap) }
        }

        /// The highest load of the last 10 minutes.
        func peak(at now: Date) -> Double? {
            peaks.filter { now.timeIntervalSince($0.time) < Self.peakSpan }.map(\.load).max()
        }

        func advice(at now: Date) -> Int? { peak(at: now).map(Charger.advice(peak:)) }
    }

    /// The notification: once per plug-in, after 2 minutes of a warning.
    struct Alert: Sendable {
        static let after: TimeInterval = 120
        private var since: Date?
        private(set) var sent = false

        /// True once per plug-in. `armed` is the Settings switch: while it is off nothing is sent, and nothing is
        /// marked sent, so turning it on in the same plug-in still tells.
        mutating func step(_ state: State, armed: Bool, now: Date) -> Bool {
            switch state {
            case .absent, .onBattery:
                since = nil
                sent = false
            case .unavailable: break
            case .notEnough, .noPower:
                since = since ?? now
                if armed, !sent, let since, now.timeIntervalSince(since) >= Self.after {
                    sent = true
                    return true
                }
            default: since = nil
            }
            return false
        }
    }

    /// What the card, the line, the menu bar and the notification need.
    struct Snapshot: Sendable, Equatable {
        var state = State.absent
        var reading: Reading?
        /// The charger to ask for while Not enough, in watts.
        var advice: Int?

        /// The card, Overview, the menu bar and the notification warn.
        var warns: Bool { state == .notEnough || state == .noPower }
    }

    /// The log line when the battery takes over from a charger that gives nothing. Above `holdFloor` a dead charger looks
    /// like macOS's choice: these numbers are what could tell them apart.
    struct Evidence: Sendable, Equatable {
        var state: State
        var percent: Int?
        var powerIn: Double
        var reason: Int64?

        func write() {
            let name = state == .noPower ? "no power" : "using the battery"
            let charge = percent.map { "\($0)%" } ?? "unknown"
            let raw = reason.map { "\($0)" } ?? "unknown"
            AppLog.charger.notice("\(name, privacy: .public): charge \(charge, privacy: .public), \(powerIn, format: .fixed(precision: 2), privacy: .public) W in, not charging reason \(raw, privacy: .public)")
        }
    }

    // MARK: Reading the Mac

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return nil }
        if CFNumberIsFloatType(number) { return number.doubleValue }
        var wide = number.int64Value
        // An unsigned 32-bit word that carries a negative number.
        if wide > Int64(Int32.max), wide <= Int64(UInt32.max) { wide -= Int64(UInt32.max) + 1 }
        return Double(wide)
    }

    private static func bool(_ value: Any?) -> Bool? {
        (value as? NSNumber).map { $0.boolValue }
    }

    /// Milliwatts to watts; a value no charger gives is no reading.
    private static func watts(_ milliwatts: Double?) -> Double? {
        guard let milliwatts, abs(milliwatts) <= 500_000 else { return nil }
        return milliwatts / 1000
    }

    /// The properties `parse` takes.
    static let keys = ["ExternalConnected", "IsCharging", "FullyCharged", "CurrentCapacity", "AdapterDetails", "PowerTelemetryData", "ChargerData"]

    /// One reading from AppleSmartBattery's properties. A key that is missing leaves its value out: without the
    /// telemetry the Mac has no card, and with any of the three powers unknown (two give the third) it is unavailable.
    static func parse(_ properties: [String: Any]) -> Read {
        guard let telemetry = properties["PowerTelemetryData"] as? [String: Any] else { return .absent }
        guard let pluggedIn = bool(properties["ExternalConnected"]) else { return .unavailable }
        var powerIn = watts(number(telemetry["SystemPowerIn"]))
        var load = watts(number(telemetry["SystemLoad"]))
        var battery = watts(number(telemetry["BatteryPower"]))
        // The charger gives what the Mac uses and what the battery takes.
        if !pluggedIn { powerIn = 0 }
        if powerIn == nil, let load, let battery { powerIn = load + battery }
        if load == nil, let powerIn, let battery { load = powerIn - battery }
        if battery == nil, let powerIn, let load { battery = powerIn - load }
        guard let powerIn, let load, let battery else { return .unavailable }
        var reading = Reading(pluggedIn: pluggedIn, powerIn: powerIn, load: load, battery: battery)
        if let details = properties["AdapterDetails"] as? [String: Any], let rated = number(details["Watts"]), rated > 0, rated <= 500 {
            reading.rated = rated
        }
        reading.charging = bool(properties["IsCharging"]) ?? false
        reading.fullyCharged = bool(properties["FullyCharged"]) ?? false
        if let charger = properties["ChargerData"] as? [String: Any], let reason = number(charger["NotChargingReason"]) {
            reading.notCharging = reason != 0
            reading.reason.raw = (charger["NotChargingReason"] as? NSNumber)?.int64Value
        }
        if let percent = number(properties["CurrentCapacity"]), (0...100).contains(percent) { reading.percent = Int(percent) }
        return .reading(reading)
    }

    /// The live reading: the registry entry and every value it gives go back before this returns.
    static func readLive() -> Read {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return .absent }
        defer { IOObjectRelease(service) }
        var properties: [String: Any] = [:]
        for key in keys {
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                properties[key] = value
            }
        }
        return parse(properties)
    }

    /// The Mac's side, so that tests and previews never read the registry or set a timer.
    @MainActor
    protocol Backend: AnyObject {
        func read() -> Read
        /// Starts reporting power-source changes; `changed` runs on the main actor.
        func start(changed: @escaping @MainActor () -> Void)
        /// Removes the power-source observer and the timer.
        func stop()
        /// One repeating timer, replacing any other; nil cancels it.
        func schedule(every interval: TimeInterval?)
    }

    /// How often it reads: every 2 s while the Battery tab is visible; otherwise every 30 s, and only while plugged in.
    /// Each power-source change reads once more. On battery with the tab hidden, nothing runs.
    static let fastInterval: TimeInterval = 2
    static let slowInterval: TimeInterval = 30

    static func interval(state: State, batteryVisible: Bool, wasPluggedIn: Bool) -> TimeInterval? {
        if state == .absent { return nil }
        if batteryVisible { return fastInterval }
        let plugged = state == .unavailable ? wasPluggedIn : state != .onBattery
        return plugged ? slowInterval : nil
    }

    /// What the notification says: the real numbers, in whole watts.
    struct Notice: Sendable, Equatable {
        var load: Int
        var give: Int
        /// None when the charger gives no power: a bigger one would not help.
        var advice: Int?
    }

    /// The key of the Settings switch; on unless it was turned off.
    static let noticeKey = "notifyChargerNotEnough"

    @MainActor
    final class Controller {
        private(set) var snapshot = Snapshot()
        /// Called when what the panel shows has changed.
        var onChange: (@MainActor () -> Void)?
        /// Called once per plug-in, after 2 minutes of a warning.
        var onAlert: (@MainActor (Notice) -> Void)?
        var alertsOn: () -> Bool = { true }
        /// Called when the state becomes `.usingBattery` or `.noPower`.
        var log: (Evidence) -> Void = { $0.write() }

        private let backend: any Backend
        private let now: () -> Date
        private var tracker = Tracker()
        private var alert = Alert()
        private var watching = false
        private var batteryVisible = false
        private var wasPluggedIn = false
        /// The last state with a reading behind it: a moment without one is no change.
        private var lastState = State.absent
        private var scheduled: TimeInterval?
        private var told: Snapshot?

        init(backend: any Backend, now: @escaping () -> Date = { .now }) {
            self.backend = backend
            self.now = now
        }

        /// At launch: the observer goes on, and the first reading decides whether it stays.
        func start() { reevaluate() }

        /// The Battery tab is visible, or it is not: the pace follows.
        func setBatteryVisible(_ visible: Bool) {
            guard visible != batteryVisible else { return }
            batteryVisible = visible
            reevaluate()
        }

        /// A power-source change, a timer, the Mac woke, the panel opened: read now.
        func reevaluate() {
            if !watching {
                watching = true
                backend.start { [weak self] in self?.reevaluate() }
            }
            let read = backend.read()
            let moment = now()
            let facts = tracker.add(read, at: moment)
            let state = Charger.state(read, facts: facts)
            var reading: Reading?
            if case .reading(let value) = read { reading = value }
            snapshot = Snapshot(state: state, reading: reading, advice: state == .notEnough ? tracker.advice(at: moment) : nil)
            if let reading, state != .unavailable { wasPluggedIn = reading.pluggedIn }
            if state != .unavailable {
                if state != lastState, state == .usingBattery || state == .noPower, let reading {
                    log(Evidence(state: state, percent: reading.percent, powerIn: reading.powerIn, reason: reading.reason.raw))
                }
                lastState = state
            }
            let armed = alertsOn()
            if alert.step(state, armed: armed, now: moment), let reading {
                AppLog.charger.notice("\(state == .noPower ? "no power" : "not enough", privacy: .public) for 2 minutes: notified")
                onAlert?(Notice(load: Int(reading.load.rounded()), give: Int(reading.powerIn.rounded()), advice: snapshot.advice))
            }
            arrange(state)
            if told != snapshot {
                told = snapshot
                onChange?()
            }
        }

        /// The app quits: the observer and the timer go.
        func shutdown() {
            backend.schedule(every: nil)
            backend.stop()
            scheduled = nil
            watching = false
        }

        private func arrange(_ state: State) {
            if state == .absent {
                // A Mac with no battery reads nothing again until the panel shows it once more.
                if watching {
                    backend.schedule(every: nil)
                    backend.stop()
                    scheduled = nil
                    watching = false
                }
                return
            }
            let wanted = Charger.interval(state: state, batteryVisible: batteryVisible, wasPluggedIn: wasPluggedIn)
            if wanted != scheduled {
                scheduled = wanted
                backend.schedule(every: wanted)
            }
        }
    }

    /// What holds the Mac's resources: the power-source run-loop source and the timer. Whatever is left when it goes
    /// is removed in `deinit`. Used on the main thread only.
    final class Handles: @unchecked Sendable {
        var changed: (@MainActor () -> Void)?
        private var source: CFRunLoopSource?
        private var timer: Timer?

        deinit { teardown() }

        func fire() { MainActor.assumeIsolated { changed?() } }

        func start(_ changed: @escaping @MainActor () -> Void) {
            stop()
            self.changed = changed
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

        private func teardown() {
            if let source {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFRunLoopSourceInvalidate(source)
            }
            source = nil
            timer?.invalidate()
            timer = nil
        }

        func schedule(every interval: TimeInterval?) {
            timer?.invalidate()
            timer = nil
            guard let interval else { return }
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.fire() }
            timer.tolerance = interval * 0.2
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        var observing: Int { (source == nil ? 0 : 1) + (timer == nil ? 0 : 1) }
    }

    /// The real Mac.
    @MainActor
    final class LiveBackend: Backend {
        let handles = Handles()

        func read() -> Read { Charger.readLive() }
        func start(changed: @escaping @MainActor () -> Void) { handles.start(changed) }
        func stop() { handles.stop() }
        func schedule(every interval: TimeInterval?) { handles.schedule(every: interval) }
    }
}

// MARK: Words

extension Charger {
    /// The sentences of the Power card, the Overview line, the menu bar and the notification.
    enum Words {
        static var title: String { String(localized: "The charger isn’t enough", comment: "Notification title and spoken in the menu bar: the battery drains while plugged in") }

        static var line: String {
            String(localized: "The charger isn’t enough: the battery is draining", comment: "One line under the card: keep it short")
        }

        static var noPowerTitle: String { String(localized: "The charger gives no power", comment: "Notification title and spoken in the menu bar: a charger is connected but delivers nothing and the battery drains") }

        static var noPowerLine: String {
            String(localized: "The charger gives no power: the battery is draining", comment: "One line under the card: keep it short")
        }

        static var noPowerAdvice: String { String(localized: "Check the charger, the cable and the port.") }

        static var usingBattery: String {
            String(localized: "macOS is using the battery before the charger (Optimized Battery Charging).", comment: "The Power card, not a warning: the charger is connected but gives about nothing and the battery powers the Mac. Apple's name of the feature, as in System Settings")
        }

        static var usedBattery: String {
            String(localized: "macOS uses the battery, plugged in", comment: "Power history, not a warning: the charger is connected but gives about nothing and the battery powers the Mac. Short: the interval follows it on the same line")
        }

        static func title(_ state: State) -> String { state == .noPower ? noPowerTitle : title }
        static func line(_ state: State) -> String { state == .noPower ? noPowerLine : line }

        static func notice(_ notice: Notice) -> String {
            guard let advice = notice.advice else { return String(localized: "The battery drains while the Mac is plugged in.") + " " + noPowerAdvice }
            return String(localized: "The battery drains while the Mac is plugged in: it uses \(notice.load) W and the charger gives \(notice.give) W. Use a charger of at least \(advice) W.")
        }

        /// Whole watts, "21 W".
        static func watts(_ value: Double) -> String { "\(Int(value.rounded())) W" }

        /// With a sign: "+63 W", "−15 W", "0 W".
        static func signed(_ value: Double) -> String {
            let whole = Int(value.rounded())
            return whole == 0 ? "0 W" : (whole > 0 ? "+" : "\u{2212}") + "\(abs(whole)) W"
        }

        enum Tone: Sendable { case good, info, warning }

        struct Verdict: Sendable, Equatable {
            var symbol: String
            var tone: Tone
            var text: String
            var advice: String?
        }

        static func advice(_ watts: Int) -> String {
            String(localized: "Use a charger of at least \(watts) W, and a cable rated for it.")
        }

        static func verdict(_ snapshot: Snapshot) -> Verdict? {
            switch snapshot.state {
            case .absent: return nil
            case .good:
                return Verdict(symbol: "checkmark.circle", tone: .good, text: String(localized: "The charger covers the Mac with room to spare."))
            case .chargingPaused(let percent):
                let text = switch percent {
                case 80?: String(localized: "Charging paused at 80% (Optimized Battery Charging). The charger covers the Mac.")
                case let percent?: String(localized: "Charging paused at \(percent)%. The charger covers the Mac.")
                case nil: String(localized: "Charging paused. The charger covers the Mac.")
                }
                return Verdict(symbol: "checkmark.circle", tone: .good, text: text)
            case .full:
                return Verdict(symbol: "checkmark.circle", tone: .good, text: String(localized: "Charged. The charger covers the Mac."))
            case .atLimit:
                return Verdict(symbol: "gauge.with.dots.needle.67percent", tone: .info, text: String(localized: "The charger is near its maximum."))
            case .notEnough:
                return Verdict(
                    symbol: "exclamationmark.triangle", tone: .warning, text: String(localized: "Not enough: the battery drains while plugged in."),
                    advice: snapshot.advice.map(advice))
            case .noPower:
                return Verdict(symbol: "exclamationmark.triangle", tone: .warning, text: noPowerLine + ".", advice: noPowerAdvice)
            case .usingBattery:
                return Verdict(symbol: "battery.50percent", tone: .info, text: usingBattery)
            case .onBattery:
                return Verdict(
                    symbol: "battery.50percent", tone: .info,
                    text: String(localized: "On battery: the Mac uses \(Int((snapshot.reading?.load ?? 0).rounded())) W."))
            case .unavailable:
                return Verdict(symbol: "questionmark.circle", tone: .info, text: String(localized: "Power reading unavailable."))
            }
        }
    }
}
