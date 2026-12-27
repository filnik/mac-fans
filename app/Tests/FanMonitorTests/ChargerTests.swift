import AppKit
import Foundation
import Testing
@testable import FanMonitor

/// A Mac that reads no registry and sets no timer: tests use it for the charger.
@MainActor
final class FakeChargerBackend: Charger.Backend {
    var next = Charger.Read.absent
    private(set) var observing = false
    private(set) var starts = 0
    private(set) var reads = 0
    private(set) var interval: TimeInterval?
    private var changed: (@MainActor () -> Void)?

    func read() -> Charger.Read {
        reads += 1
        return next
    }

    func start(changed: @escaping @MainActor () -> Void) {
        observing = true
        starts += 1
        self.changed = changed
    }

    func stop() {
        observing = false
        changed = nil
    }

    func schedule(every interval: TimeInterval?) { self.interval = interval }

    var clean: Bool { !observing && interval == nil }

    /// The power-source event the Mac would report.
    func send() { changed?() }
}

/// The rules are values that mutate: `#expect` wants to read them through a reference.
private final class TrackerBox {
    var value = Charger.Tracker()
    func add(_ read: Charger.Read, at now: Date) -> Charger.Facts { value.add(read, at: now) }
    var samples: [Charger.Tracker.Sample] { value.samples }
    var peaks: [(time: Date, load: Double)] { value.peaks }
    var notEnough: Bool { value.drain == .notEnough }
    func peak(at now: Date) -> Double? { value.peak(at: now) }
    func advice(at now: Date) -> Int? { value.advice(at: now) }
}

private extension Charger.Facts {
    var notEnough: Bool { drain == .notEnough }
}

private final class AlertBox {
    var value = Charger.Alert()
    func step(_ state: Charger.State, armed: Bool, now: Date) -> Bool { value.step(state, armed: armed, now: now) }
    var sent: Bool { value.sent }
}

private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func reading(
    battery: Double = 10, powerIn: Double = 40, load: Double = 30, rated: Double? = 100, pluggedIn: Bool = true,
    charging: Bool = true, full: Bool = false, notCharging: Bool = false, percent: Int? = 50
) -> Charger.Read {
    .reading(Charger.Reading(
        pluggedIn: pluggedIn, rated: rated, powerIn: powerIn, load: load, battery: battery, charging: charging,
        fullyCharged: full, notCharging: notCharging, percent: percent))
}

/// What AppleSmartBattery gives on the Mac the design was drawn from (milliwatts), with the adapter's identifiers in it.
private func fixture(_ changes: [String: Any] = [:]) -> [String: Any] {
    var properties: [String: Any] = [
        "ExternalConnected": true, "IsCharging": true, "FullyCharged": false, "CurrentCapacity": 63,
        "AdapterDetails": ["Watts": 100, "SerialString": "SERIAL", "Manufacturer": "Maker", "Model": "0x1"],
        "PowerTelemetryData": ["SystemPowerIn": 84109, "SystemLoad": 20875, "BatteryPower": 63234],
        "ChargerData": ["NotChargingReason": 0, "SlowChargingReason": 0],
    ]
    properties.merge(changes) { $1 }
    return properties
}

struct ChargerParseTests {
    @Test func `the real values become readings in watts`() {
        guard case .reading(let value) = Charger.parse(fixture()) else { Issue.record("no reading"); return }
        #expect(value.pluggedIn && value.charging && !value.fullyCharged && !value.notCharging)
        #expect(value.rated == 100 && value.percent == 63)
        #expect(abs(value.powerIn - 84.109) < 1e-9 && abs(value.load - 20.875) < 1e-9 && abs(value.battery - 63.234) < 1e-9)
        #expect(Charger.Words.watts(value.powerIn) == "84 W" && Charger.Words.watts(value.load) == "21 W")
        #expect(Charger.Words.signed(value.battery) == "+63 W")
    }

    @Test func `a Mac with no battery or no telemetry has no card`() {
        #expect(Charger.parse([:]) == .absent)
        var properties = fixture()
        properties["PowerTelemetryData"] = nil
        #expect(Charger.parse(properties) == .absent)
    }

    @Test func `a missing key leaves its value out and a missing power is worked out from the other two`() {
        var properties = fixture()
        properties["AdapterDetails"] = nil
        properties["ChargerData"] = nil
        properties["CurrentCapacity"] = nil
        guard case .reading(let value) = Charger.parse(properties) else { Issue.record("no reading"); return }
        #expect(value.rated == nil && !value.notCharging && value.percent == nil)
        properties["PowerTelemetryData"] = ["SystemPowerIn": 84109, "BatteryPower": 63234]
        guard case .reading(let derived) = Charger.parse(properties) else { Issue.record("no reading"); return }
        #expect(abs(derived.load - 20.875) < 1e-9)
        properties["PowerTelemetryData"] = ["SystemPowerIn": 84109]
        #expect(Charger.parse(properties) == .unavailable)
        properties["PowerTelemetryData"] = [String: Any]()
        #expect(Charger.parse(properties) == .unavailable)
        #expect(Charger.parse(fixture(["ExternalConnected": NSNull()])) == .unavailable)
    }

    @Test func `the raw reason it is not charging is kept and does not make a reading differ`() {
        func read(_ reason: Any) -> Charger.Reading? {
            guard case .reading(let value) = Charger.parse(fixture(["ChargerData": ["NotChargingReason": reason]])) else { return nil }
            return value
        }
        #expect(read(4)?.reason.raw == 4 && read(Int64(1) << 40)?.reason.raw == 1 << 40 && read("4")?.reason.raw == nil)
        #expect(read(4)?.notCharging == true && read(0)?.notCharging == false)
        #expect(Charger.Snapshot(state: .good, reading: read(4)) == Charger.Snapshot(state: .good, reading: read(8)))
    }

    @Test func `unplugged the power in is always 0 so a leftover one does not add to the load`() {
        let telemetry: [String: Any] = ["SystemPowerIn": 22000, "BatteryPower": -12000]
        let read = Charger.parse(fixture(["ExternalConnected": false, "PowerTelemetryData": telemetry]))
        guard case .reading(let value) = read else { Issue.record("no reading"); return }
        #expect(value.powerIn == 0 && value.load == 12 && value.battery == -12)
    }

    @Test func `a draining battery is negative whether it comes signed or as an unsigned word`() {
        for raw: Any in [-15000, Int64(-15000), NSNumber(value: UInt32(bitPattern: -15000)), NSNumber(value: UInt64(bitPattern: -15000))] {
            let telemetry: [String: Any] = ["SystemPowerIn": 30000, "SystemLoad": 45000, "BatteryPower": raw]
            guard case .reading(let value) = Charger.parse(fixture(["PowerTelemetryData": telemetry])) else { Issue.record("no reading"); return }
            #expect(abs(value.battery + 15) < 1e-9)
        }
        #expect(Charger.Words.signed(-15) == "\u{2212}15 W" && Charger.Words.signed(0.2) == "0 W")
    }

    @Test func `a value no charger gives is no reading and a bad rating is none`() {
        let telemetry: [String: Any] = ["SystemPowerIn": 9_999_999, "SystemLoad": 45000, "BatteryPower": -1000]
        #expect(Charger.parse(fixture(["PowerTelemetryData": telemetry])) != .absent)
        guard case .reading(let value) = Charger.parse(fixture(["PowerTelemetryData": telemetry, "AdapterDetails": ["Watts": 0]])) else {
            Issue.record("a power worked out from the other two is still a reading"); return
        }
        #expect(value.rated == nil && abs(value.powerIn - 44) < 1e-9)
    }

    @Test func `on battery the charger gives nothing and the Mac uses what the battery gives`() {
        let telemetry: [String: Any] = ["SystemLoad": 12000, "BatteryPower": -12000]
        guard case .reading(let value) = Charger.parse(fixture(["ExternalConnected": false, "IsCharging": false, "PowerTelemetryData": telemetry])) else {
            Issue.record("no reading"); return
        }
        #expect(!value.pluggedIn && value.powerIn == 0 && abs(value.load - 12) < 1e-9)
        #expect(Charger.state(.reading(value), facts: Charger.Facts()) == .onBattery)
    }
}

struct ChargerStateTests {
    @Test func `the states of one reading`() {
        func state(_ read: Charger.Read, _ facts: Charger.Facts = .init()) -> Charger.State { Charger.state(read, facts: facts) }
        #expect(state(.absent) == .absent && state(.unavailable) == .unavailable)
        #expect(state(reading(pluggedIn: false)) == .onBattery)
        #expect(state(reading()) == .good)
        #expect(state(reading(charging: false, full: true, notCharging: true, percent: 100)) == .full)
        #expect(state(reading(charging: false, notCharging: true, percent: 100)) == .full)
        #expect(state(reading(battery: 0, charging: false, notCharging: true, percent: 80)) == .chargingPaused(percent: 80))
        #expect(state(reading(charging: false, notCharging: false, percent: 80)) == .good)
    }

    @Test func `when two hold the worse wins in the order Not enough and At the limit and the rest`() {
        let paused = reading(battery: 0, charging: false, notCharging: true, percent: 80)
        let full = reading(charging: false, full: true, percent: 100)
        for read in [paused, full, reading()] {
            #expect(Charger.state(read, facts: Charger.Facts(drain: .notEnough, atLimit: true)) == .notEnough)
            #expect(Charger.state(read, facts: Charger.Facts(atLimit: true)) == .atLimit)
        }
        #expect(Charger.state(paused, facts: Charger.Facts()) == .chargingPaused(percent: 80))
        #expect(Charger.state(full, facts: Charger.Facts()) == .full)
        // On battery nothing is a warning, and an unreadable Mac says so.
        #expect(Charger.state(reading(pluggedIn: false), facts: Charger.Facts(drain: .notEnough, atLimit: true)) == .onBattery)
        #expect(Charger.state(.unavailable, facts: Charger.Facts(drain: .notEnough)) == .unavailable)
    }

    @Test func `the advice is the next standard size at or above the peak plus 10 percent`() {
        #expect(Charger.advice(peak: 45) == 60)  // 49.5
        #expect(Charger.advice(peak: 27) == 30)  // 29.7
        #expect(Charger.advice(peak: 30) == 35)  // 33
        #expect(Charger.advice(peak: 31.8) == 35)  // 34.98
        #expect(Charger.advice(peak: 90) == 100)  // 99
        #expect(Charger.advice(peak: 91) == 140)  // 100.1
        #expect(Charger.advice(peak: 140) == 140 && Charger.advice(peak: 500) == 140)
        #expect(Charger.advice(peak: 0) == 30)
        #expect(Charger.sizes == [30, 35, 45, 60, 65, 70, 96, 100, 140])
    }

    @Test func `the verdicts use the design's words and Not enough carries the advice`() {
        func words(_ state: Charger.State, load: Double = 12, advice: Int? = nil) -> Charger.Words.Verdict? {
            var snapshot = Charger.Snapshot(state: state, reading: nil, advice: advice)
            if case .reading(let value) = reading(load: load) { snapshot.reading = value }
            return Charger.Words.verdict(snapshot)
        }
        #expect(words(.absent) == nil)
        #expect(words(.good)?.text == "The charger covers the Mac with room to spare.")
        #expect(words(.chargingPaused(percent: 80))?.text == "Charging paused at 80% (Optimized Battery Charging). The charger covers the Mac.")
        #expect(words(.atLimit)?.text == "The charger is near its maximum.")
        #expect(words(.onBattery)?.text == "On battery: the Mac uses 12 W.")
        #expect(words(.full)?.text == "Charged. The charger covers the Mac.")
        #expect(words(.unavailable)?.text == "Power reading unavailable.")
        let not = words(.notEnough, advice: 60)
        #expect(not?.text == "Not enough: the battery drains while plugged in." && not?.tone == .warning)
        #expect(not?.advice == "Use a charger of at least 60 W, and a cable rated for it.")
        #expect(Charger.Words.notice(Charger.Notice(load: 45, give: 30, advice: 60))
            == "The battery drains while the Mac is plugged in: it uses 45 W and the charger gives 30 W. Use a charger of at least 60 W.")
    }
}

struct ChargerTrackerTests {
    /// One reading a `step` seconds apart, from `start`.
    private func run(
        _ tracker: TrackerBox, seconds: Int, step: Int = 2, from: Int = 0, _ read: Charger.Read
    ) -> Charger.Facts {
        var facts = Charger.Facts()
        for second in stride(from: from, through: from + seconds, by: step) {
            facts = tracker.add(read, at: start.addingTimeInterval(Double(second)))
        }
        return facts
    }

    private let draining = reading(battery: -15, powerIn: 30, load: 45, rated: 30, charging: false, percent: 60)

    @Test func `the battery must drain more than 1 W on average over readings 20 s apart`() {
        let tracker = TrackerBox()
        #expect(!tracker.add(draining, at: start).notEnough)
        #expect(!tracker.add(draining, at: start.addingTimeInterval(10)).notEnough)
        #expect(tracker.add(draining, at: start.addingTimeInterval(20)).notEnough)
        let calm = TrackerBox()
        #expect(!run(calm, seconds: 120, reading(battery: -0.9)).notEnough)
        let exact = TrackerBox()
        #expect(!run(exact, seconds: 120, reading(battery: -1)).notEnough)
        let small = TrackerBox()
        #expect(run(small, seconds: 60, reading(battery: -1.5)).notEnough)
    }

    @Test func `a short dip does not make a warning and one reading is no average`() {
        let tracker = TrackerBox()
        _ = run(tracker, seconds: 60, reading(battery: 20))
        // 30 s of heavy drain on top of 60 s of charging: the average over the last 60 s is still above -1 W.
        var facts = Charger.Facts()
        for second in stride(from: 62, through: 76, by: 2) { facts = tracker.add(reading(battery: -15), at: start.addingTimeInterval(Double(second))) }
        #expect(!facts.notEnough)
        let one = TrackerBox()
        #expect(!one.add(draining, at: start).notEnough)
    }

    @Test func `Not enough clears after 60 s without draining and not before`() {
        let tracker = TrackerBox()
        #expect(run(tracker, seconds: 40, draining).notEnough)
        var facts = Charger.Facts()
        for second in stride(from: 42, through: 98, by: 2) { facts = tracker.add(reading(battery: 5), at: start.addingTimeInterval(Double(second))) }
        // The last drain was at 40 s: 58 s ago.
        #expect(facts.notEnough)
        facts = tracker.add(reading(battery: 5), at: start.addingTimeInterval(100))
        #expect(!facts.notEnough)
        // A drain again, a minute later, brings it back.
        #expect(run(tracker, seconds: 60, from: 110, draining).notEnough)
    }

    @Test func `a drain older than the window does not count`() {
        let tracker = TrackerBox()
        _ = tracker.add(draining, at: start)
        _ = tracker.add(draining, at: start.addingTimeInterval(30))
        // 30 s readings, the old two fall out of the window: the average is of what is left.
        let facts = run(tracker, seconds: 120, step: 30, from: 100, reading(battery: 8))
        #expect(!facts.notEnough)
        #expect(tracker.samples.allSatisfy { $0.battery == 8 })
    }

    @Test func `unplugging starts the windows again`() {
        let tracker = TrackerBox()
        #expect(run(tracker, seconds: 40, draining).notEnough)
        #expect(tracker.add(reading(pluggedIn: false), at: start.addingTimeInterval(42)) == Charger.Facts())
        #expect(tracker.samples.isEmpty && !tracker.notEnough)
        #expect(!tracker.add(draining, at: start.addingTimeInterval(44)).notEnough)
    }

    @Test func `At the limit needs 60 s at 90 percent of the rating with the battery not draining`() {
        let near = reading(battery: 1, powerIn: 27.5, load: 26, rated: 30)
        let tracker = TrackerBox()
        #expect(!run(tracker, seconds: 58, near).atLimit)
        #expect(tracker.add(near, at: start.addingTimeInterval(60)).atLimit)
        // Dropping under 90% for one reading starts the minute again.
        #expect(!tracker.add(reading(battery: 1, powerIn: 26.9, load: 26, rated: 30), at: start.addingTimeInterval(62)).atLimit)
        #expect(!tracker.add(near, at: start.addingTimeInterval(64)).atLimit)
        #expect(run(tracker, seconds: 62, from: 66, near).atLimit)
        let unrated = TrackerBox()
        #expect(!run(unrated, seconds: 120, reading(battery: 1, powerIn: 27, load: 26, rated: nil)).atLimit)
    }

    @Test func `a drain makes it Not enough and not At the limit`() {
        let tracker = TrackerBox()
        let facts = run(tracker, seconds: 120, reading(battery: -15, powerIn: 30, load: 45, rated: 30))
        #expect(facts.notEnough && !facts.atLimit)
        #expect(Charger.state(draining, facts: facts) == .notEnough)
    }

    @Test func `the peak is the highest load of the last 10 minutes and the advice follows it`() {
        let tracker = TrackerBox()
        _ = tracker.add(reading(load: 45), at: start)
        _ = tracker.add(reading(load: 20), at: start.addingTimeInterval(300))
        #expect(tracker.peak(at: start.addingTimeInterval(300)) == 45 && tracker.advice(at: start.addingTimeInterval(300)) == 60)
        // At 10 minutes the 45 W reading is out.
        _ = tracker.add(reading(load: 20), at: start.addingTimeInterval(600))
        #expect(tracker.peak(at: start.addingTimeInterval(600)) == 20 && tracker.advice(at: start.addingTimeInterval(600)) == 30)
        #expect(TrackerBox().advice(at: start) == nil)
    }

    @Test func `the peak buffer and the window have a fixed cap that more readings than it do not cross`() {
        let tracker = TrackerBox()
        // Three times the cap of readings within a few seconds of each other: only the cap is kept.
        for index in 0..<(Charger.Tracker.peakCap * 3) {
            _ = tracker.add(reading(load: Double(index % 50)), at: start.addingTimeInterval(Double(index) * 0.1))
        }
        #expect(tracker.peaks.count == Charger.Tracker.peakCap)
        #expect(tracker.samples.count == Charger.Tracker.sampleCap)
        // The oldest were dropped, the newest kept.
        let last = Double(Charger.Tracker.peakCap * 3 - 1) * 0.1
        #expect(tracker.peaks.last?.time == start.addingTimeInterval(last))
        #expect(tracker.samples.last?.time == start.addingTimeInterval(last))
        let oldestSample = Double(Charger.Tracker.peakCap * 3 - Charger.Tracker.sampleCap) * 0.1
        #expect(tracker.samples.first?.time == start.addingTimeInterval(oldestSample))
        #expect(tracker.peaks.first.map { $0.time > start.addingTimeInterval(last - Double(Charger.Tracker.peakCap) * 0.1 - 0.01) } == true)
        // And by time: a day of 30 s readings keeps 10 minutes.
        let day = TrackerBox()
        for index in 0..<2880 { _ = day.add(reading(), at: start.addingTimeInterval(Double(index) * 30)) }
        #expect(day.peaks.count == 20)
        #expect(day.samples.map(\.time) == [2878, 2879].map { start.addingTimeInterval(Double($0) * 30) })
    }
}

struct ChargerAlertTests {
    @Test func `one notification per plug in after 2 minutes of Not enough`() {
        let alert = AlertBox()
        #expect(!alert.step(.notEnough, armed: true, now: start))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(119)))
        #expect(alert.step(.notEnough, armed: true, now: start.addingTimeInterval(120)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(500)))
        // It clears and comes back, with the charger still plugged in: nothing new.
        #expect(!alert.step(.good, armed: true, now: start.addingTimeInterval(600)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(700)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(900)))
        // Unplugged and plugged in again: it tells again.
        #expect(!alert.step(.onBattery, armed: true, now: start.addingTimeInterval(1000)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(1100)))
        #expect(alert.step(.notEnough, armed: true, now: start.addingTimeInterval(1220)))
    }

    @Test func `a minute of something else restarts the 2 minutes`() {
        let alert = AlertBox()
        #expect(!alert.step(.notEnough, armed: true, now: start))
        #expect(!alert.step(.good, armed: true, now: start.addingTimeInterval(100)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(110)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(229)))
        #expect(alert.step(.notEnough, armed: true, now: start.addingTimeInterval(230)))
    }

    @Test func `with the switch off nothing is sent and turning it on later still tells`() {
        let alert = AlertBox()
        #expect(!alert.step(.notEnough, armed: false, now: start))
        #expect(!alert.step(.notEnough, armed: false, now: start.addingTimeInterval(300)) && !alert.sent)
        #expect(alert.step(.notEnough, armed: true, now: start.addingTimeInterval(310)))
    }

    @Test func `an unreadable moment does not reset the plug in`() {
        let alert = AlertBox()
        _ = alert.step(.notEnough, armed: true, now: start)
        _ = alert.step(.unavailable, armed: true, now: start.addingTimeInterval(60))
        #expect(alert.step(.notEnough, armed: true, now: start.addingTimeInterval(121)))
        #expect(!alert.step(.unavailable, armed: true, now: start.addingTimeInterval(200)))
        #expect(!alert.step(.notEnough, armed: true, now: start.addingTimeInterval(400)))
    }
}

@MainActor
private final class Clock {
    var now = start
}

@MainActor
struct ChargerControllerTests {
    private func make(_ backend: FakeChargerBackend, _ clock: Clock) -> Charger.Controller {
        Charger.Controller(backend: backend, now: { clock.now })
    }

    @Test func `the pace is 2 s on the Battery tab and 30 s plugged in and nothing on battery`() {
        #expect(Charger.interval(state: .good, batteryVisible: true, wasPluggedIn: true) == 2)
        #expect(Charger.interval(state: .onBattery, batteryVisible: true, wasPluggedIn: false) == 2)
        #expect(Charger.interval(state: .good, batteryVisible: false, wasPluggedIn: true) == 30)
        #expect(Charger.interval(state: .notEnough, batteryVisible: false, wasPluggedIn: true) == 30)
        #expect(Charger.interval(state: .onBattery, batteryVisible: false, wasPluggedIn: false) == nil)
        #expect(Charger.interval(state: .unavailable, batteryVisible: false, wasPluggedIn: true) == 30)
        #expect(Charger.interval(state: .unavailable, batteryVisible: false, wasPluggedIn: false) == nil)
        #expect(Charger.interval(state: .absent, batteryVisible: true, wasPluggedIn: true) == nil)
    }

    @Test func `it reads plugged in and follows the tab and the power source`() {
        let backend = FakeChargerBackend(), clock = Clock()
        let controller = make(backend, clock)
        backend.next = reading()
        controller.start()
        #expect(backend.observing && backend.interval == 30 && controller.snapshot.state == .good)
        controller.setBatteryVisible(true)
        #expect(backend.interval == 2)
        controller.setBatteryVisible(false)
        #expect(backend.interval == 30)
        let reads = backend.reads
        controller.setBatteryVisible(false)
        #expect(backend.reads == reads)
        backend.next = reading(pluggedIn: false)
        backend.send()
        #expect(controller.snapshot.state == .onBattery && backend.interval == nil && backend.observing)
        backend.next = reading()
        backend.send()
        #expect(backend.interval == 30)
        controller.shutdown()
        #expect(backend.clean)
    }

    @Test func `a Mac with no battery reads once and then holds nothing`() {
        let backend = FakeChargerBackend(), clock = Clock()
        let controller = make(backend, clock)
        var changes = 0
        controller.onChange = { changes += 1 }
        controller.start()
        controller.setBatteryVisible(true)
        #expect(controller.snapshot.state == .absent && backend.clean && changes <= 1)
        #expect(controller.snapshot.reading == nil && controller.snapshot.advice == nil)
    }

    @Test func `Not enough tells once with the real numbers and starts again after an unplug`() {
        let backend = FakeChargerBackend(), clock = Clock()
        let controller = make(backend, clock)
        var told: [Charger.Notice] = []
        controller.onAlert = { told.append($0) }
        backend.next = reading(battery: -15, powerIn: 30, load: 45, rated: 30, charging: false)
        controller.start()
        controller.setBatteryVisible(true)
        for _ in 0..<150 {
            clock.now.addTimeInterval(2)
            controller.reevaluate()
        }
        #expect(controller.snapshot.state == .notEnough && controller.snapshot.advice == 60)
        #expect(told == [Charger.Notice(load: 45, give: 30, advice: 60)])
        backend.next = reading(battery: -12, powerIn: 0, load: 12, pluggedIn: false)
        controller.reevaluate()
        #expect(controller.snapshot.state == .onBattery && told.count == 1)
        backend.next = reading(battery: -15, powerIn: 30, load: 45, rated: 30, charging: false)
        for _ in 0..<150 {
            clock.now.addTimeInterval(2)
            controller.reevaluate()
        }
        #expect(told.count == 2)
    }

    @Test func `the switch decides and it is read when the time comes`() {
        let backend = FakeChargerBackend(), clock = Clock()
        let controller = make(backend, clock)
        var told = 0
        var on = false
        controller.onAlert = { _ in told += 1 }
        controller.alertsOn = { on }
        backend.next = reading(battery: -15, powerIn: 30, load: 45, rated: 30, charging: false)
        controller.start()
        for _ in 0..<150 {
            clock.now.addTimeInterval(2)
            controller.reevaluate()
        }
        #expect(told == 0)
        on = true
        clock.now.addTimeInterval(2)
        controller.reevaluate()
        #expect(told == 1)
    }

    @Test func `only a change of what is shown reaches the panel`() {
        let backend = FakeChargerBackend(), clock = Clock()
        let controller = make(backend, clock)
        var changes = 0
        controller.onChange = { changes += 1 }
        backend.next = reading()
        controller.start()
        #expect(changes == 1)
        controller.reevaluate()
        controller.reevaluate()
        #expect(changes == 1)
        backend.next = reading(battery: 11)
        controller.reevaluate()
        #expect(changes == 2)
    }

    @Test func `the log line comes when the state becomes a charger that gives nothing and not at each reading`() {
        let backend = FakeChargerBackend(), clock = Clock()
        let controller = make(backend, clock)
        var lines: [Charger.Evidence] = []
        controller.log = { lines.append($0) }
        func run(_ read: Charger.Read, readings: Int = 30) {
            backend.next = read
            for _ in 0..<readings {
                controller.reevaluate()
                clock.now.addTimeInterval(2)
            }
        }
        func idle(_ percent: Int) -> Charger.Read {
            guard case .reading(var value) = reading(battery: -20, powerIn: 0.15, load: 20.15, charging: false, percent: percent) else {
                return .unavailable
            }
            value.reason.raw = 4
            return .reading(value)
        }
        run(idle(90))
        #expect(lines == [Charger.Evidence(state: .usingBattery, percent: 90, powerIn: 0.15, reason: 4)])
        #expect(lines.first?.reason == 4)
        run(idle(89))
        run(.unavailable, readings: 3)
        run(idle(89))
        #expect(lines.count == 1)
        run(idle(70))
        #expect(lines.map(\.state) == [.usingBattery, .noPower] && lines.last?.percent == 70)
        run(reading())
        run(idle(90))
        #expect(lines.map(\.state) == [.usingBattery, .noPower, .usingBattery])
    }

    @Test func `the live backend holds an observer only while started and nothing after stop`() {
        let backend = Charger.LiveBackend()
        backend.start {}
        backend.schedule(every: 30)
        #expect(backend.handles.observing == 2)
        backend.schedule(every: nil)
        #expect(backend.handles.observing == 1)
        backend.stop()
        #expect(backend.handles.observing == 0)
    }
}

struct ChargerShownTests {
    private func model(_ snapshot: Charger.Snapshot, _ changes: [String: Any] = [:], awake: KeepAwake.Snapshot = .init()) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2(changes)), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now,
            calendar: Samples.utc, awake: awake, charger: snapshot)
    }

    private let notEnough = Charger.Snapshot(state: .notEnough, reading: nil, advice: 60)

    @Test func `the plug comes after the cup and before the call badge and the triangle shows alone`() {
        var state = MenuBarState(text: "63°", tone: .plain, warning: false, accessibilityLabel: "")
        state.charger = true
        #expect(MenuBarLabel.signs(state) == [.plug])
        state.keepAwake = true
        state.hand = true
        state.badge = true
        #expect(MenuBarLabel.signs(state) == [.hand, .cup, .plug, .badge])
        state.quiet = true
        #expect(MenuBarLabel.signs(state) == [.quiet, .cup, .plug, .badge])
        state.warning = true
        #expect(MenuBarLabel.signs(state) == [.warning])
    }

    @MainActor @Test func `the plug is drawn and a change of the plug redraws the item`() {
        var state = MenuBarState(text: "63°", tone: .plain, warning: false, accessibilityLabel: "a")
        let title = MenuBarLabel.title(state, dark: false, plain: .black)
        #expect(MenuBarLabel.image(state, title: title) == nil)
        state.charger = true
        #expect(MenuBarLabel.image(state, title: title) != nil)
        #expect(NSImage(systemSymbolName: Charger.symbol, accessibilityDescription: nil) != nil)
        #expect(MenuBarLabel.change(from: (MenuBarState(text: "63°", tone: .plain, warning: false, accessibilityLabel: "a"), false), to: state, dark: false) == .redraw)
    }

    @Test func `the menu bar and its spoken label follow Not enough`() {
        #expect(model(notEnough).menu.charger)
        #expect(model(notEnough).menu.accessibilityLabel.hasSuffix(". The charger isn’t enough"))
        #expect(!model(Charger.Snapshot(state: .atLimit, reading: nil, advice: nil)).menu.charger)
        #expect(!model(Charger.Snapshot()).menu.charger)
        #expect(!model(Charger.Snapshot(state: .onBattery, reading: nil, advice: nil)).menu.accessibilityLabel.contains("charger"))
    }

    @Test func `the Overview line comes after a fan that does not turn and before the Keep awake lines`() {
        let until = Samples.now.addingTimeInterval(3600)
        let holding = KeepAwake.Snapshot(choice: .h1, state: .on, expires: until)
        #expect(model(notEnough).statusLine == .chargerNotEnough)
        #expect(model(notEnough, awake: holding).statusLine == .chargerNotEnough)
        #expect(model(Charger.Snapshot(), awake: holding).statusLine == .keepAwakeOn(until: until))
        #expect(model(Charger.Snapshot(state: .good, reading: nil, advice: nil)).statusLine == .holdingHot)
        #expect(Charger.Words.line == "The charger isn’t enough: the battery is draining")
    }

    @Test func `the flow bar splits what the charger gives into the Mac and the battery against the rating`() {
        let good = Charger.Flow(Charger.Reading(pluggedIn: true, rated: 100, powerIn: 84.1, load: 20.9, battery: 63.2))
        #expect(abs(good.fromCharger - 20.9) < 1e-9 && good.fromBattery == 0 && abs(good.charge - 63.2) < 1e-9)
        #expect(good.scale == 100 && abs(good.spare - 15.9) < 1e-9)
        let short = Charger.Flow(Charger.Reading(pluggedIn: true, rated: 30, powerIn: 30, load: 45, battery: -15))
        #expect(short.fromCharger == 30 && short.fromBattery == 15 && short.charge == 0 && short.spare == 0 && short.scale == 45)
        let unrated = Charger.Flow(Charger.Reading(pluggedIn: true, rated: nil, powerIn: 20, load: 20, battery: 0))
        #expect(unrated.scale == 20 && unrated.rated == nil)
        #expect(Charger.Flow(Charger.Reading()).scale == 1)
    }

    @Test func `the Settings switch is on unless turned off and has its own section in General`() {
        #expect(SettingsModel().chargerNotice)
        #expect(SettingsTab.general.sections.last == .notifications && SettingsSection.notifications.tab == .general)
        #expect(model(.init()).settings.chargerNotice)
    }
}

/// Verdicts that nothing stands behind any more: after a sleep, and after the charger works again.
@MainActor
struct ChargerStaleVerdictTests {
    @MainActor private final class Mac {
        let backend = FakeChargerBackend()
        private let clock = Clock()
        let controller: Charger.Controller
        private(set) var told: [Charger.Notice] = []

        init() {
            let clock = clock
            controller = Charger.Controller(backend: backend, now: { clock.now })
            controller.onAlert = { [unowned self] in told.append($0) }
        }

        var state: Charger.State { controller.snapshot.state }

        /// One reading now, and the clock moves on.
        @discardableResult func read(_ read: Charger.Read, step: Int = 2) -> Charger.State {
            backend.next = read
            controller.reevaluate()
            clock.now.addTimeInterval(Double(step))
            return state
        }

        func run(_ value: Charger.Read, for seconds: Int, step: Int = 2) {
            for _ in Swift.stride(from: 0, to: seconds, by: step) { read(value, step: step) }
        }

        func sleep(hours: Double = 8) { clock.now.addTimeInterval(hours * 3600) }
    }

    private let weak = reading(battery: -8, powerIn: 28, load: 36, rated: 30, charging: false, percent: 60)
    private let dead = reading(battery: -20, powerIn: 0.1, load: 20.1, rated: 60, charging: false, percent: 60)
    private let working = reading(battery: 30, powerIn: 60, load: 30, rated: 60, percent: 60)
    private let full = reading(battery: 0, powerIn: 20, load: 20, rated: 60, charging: false, full: true, percent: 100)

    @Test func `a warning from before a sleep goes with a calm first reading`() {
        let mac = Mac()
        mac.run(weak, for: 62)
        #expect(mac.state == .notEnough && mac.told.isEmpty)
        mac.sleep()
        #expect(mac.read(full) == .full)
        mac.run(full, for: 300)
        #expect(mac.told.isEmpty)
    }

    @Test func `a warning from before a sleep goes with a first reading that drains for a moment`() {
        let mac = Mac()
        mac.run(weak, for: 62)
        #expect(mac.state == .notEnough)
        mac.sleep()
        // The battery carries the Mac until the charger takes over.
        #expect(mac.read(reading(battery: -30, powerIn: 20, load: 50, rated: 60, percent: 100)) == .good)
        mac.run(full, for: 300)
        #expect(mac.state == .full && mac.told.isEmpty)
    }

    @Test func `At the limit does not count the hours asleep`() {
        let near = reading(battery: 1, powerIn: 27.5, load: 26, rated: 30)
        let mac = Mac()
        mac.run(near, for: 62)
        #expect(mac.state == .atLimit)
        mac.sleep()
        #expect(mac.read(near) == .good)
        mac.run(near, for: 58)
        #expect(mac.state == .good)
        mac.read(near)
        #expect(mac.state == .atLimit)
    }

    @Test func `no power goes with the first reading that has it and the notification due right then is not sent`() {
        let mac = Mac()
        while mac.state != .noPower { mac.read(dead) }
        // 2 minutes of the warning are 8 s away when the plug is pushed in.
        mac.run(dead, for: 110)
        #expect(mac.state == .noPower && mac.told.isEmpty)
        #expect(mac.read(working) == .good)
        mac.run(working, for: 40)
        #expect(mac.told.isEmpty)
    }

    @Test func `a charger that gave again for a while is believed at once the next time`() {
        let mac = Mac()
        mac.run(dead, for: 30)
        #expect(mac.read(working) == .good)
        mac.run(working, for: 600)
        mac.run(dead, for: 30)
        #expect(mac.state == .noPower)
        #expect(mac.read(working) == .good)
    }

    /// Readings every `step` seconds; the contact is lost for `off` seconds and back for `on`, over and over, and `back`
    /// is what the battery takes meanwhile.
    @Test(arguments: [(2, 10, 10, 0), (2, 30, 6, 30), (2, 40, 10, 30), (2, 70, 10, 30), (2, 40, 10, 0),
                      (30, 30, 30, 0), (30, 60, 30, 30), (30, 90, 30, 30)])
    func `a charger that keeps coming and going ends in a warning and one notification`(step: Int, off: Int, on: Int, back: Int) {
        let again = reading(battery: Double(back), powerIn: 30 + Double(back), load: 30, rated: 60, percent: 60)
        let mac = Mac()
        for _ in 0..<(900 / (off + on) + 1) {
            mac.run(dead, for: off, step: step)
            mac.run(again, for: on, step: step)
        }
        #expect(mac.told.count == 1)
    }
}
