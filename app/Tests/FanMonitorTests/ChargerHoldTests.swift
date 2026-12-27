import Foundation
import Testing
@testable import FanMonitor

/// 26 December, 22:48 to 23:52: a 140 W charger, then the battery alone, then the charger again from 23:13, which gave
/// about nothing until 23:45 while the battery went from 94% to 80%. The minute records of `power-1m.ring`, power only.
private enum Episode {
    static let first = 22 * 60 + 48
    static let base = 1_800_000_000.0

    /// Charger, Mac, battery, percent, plugged in.
    static let minutes: [(Double, Double, Double, Int, Bool)] = [
        (32.65, 32.65, 0.00, 100, true),
        (29.58, 29.58, 0.00, 100, true),
        (31.72, 31.72, 0.00, 100, true),
        (38.61, 38.61, 0.00, 100, true),
        (0.00, 34.71, 0.00, 100, false),
        (0.00, 29.11, -23.32, 100, false),
        (0.00, 20.82, -20.82, 100, false),
        (0.00, 27.15, -27.15, 100, false),
        (0.00, 20.95, -20.95, 100, false),
        (0.00, 31.91, -31.91, 100, false),
        (0.00, 29.65, -29.65, 100, false),
        (0.00, 22.58, -22.58, 100, false),
        (0.00, 13.48, -13.48, 100, false),
        (0.00, 20.32, -20.32, 100, false),
        (0.00, 24.47, -24.47, 100, false),
        (0.00, 32.44, -32.44, 100, false),
        (0.00, 13.28, -13.28, 100, false),
        (0.00, 7.89, -7.89, 100, false),
        (0.00, 18.26, -18.26, 100, false),
        (0.00, 35.10, -35.10, 99, false),
        (0.00, 65.56, -65.56, 98, false),
        (0.00, 58.28, -58.28, 97, false),
        (0.00, 50.83, -50.83, 97, false),
        (0.00, 40.23, -40.23, 96, false),
        (0.00, 53.77, -53.77, 95, false),
        (4.33, 36.52, -32.19, 94, true),
        (0.15, 19.36, -19.21, 94, true),
        (0.15, 20.49, -20.34, 93, true),
        (0.13, 48.74, -48.60, 93, true),
        (0.15, 23.15, -23.00, 93, true),
        (0.15, 34.34, -34.19, 92, true),
        (0.14, 55.13, -55.00, 92, true),
        (0.15, 19.03, -18.88, 91, true),
        (0.14, 28.26, -28.12, 91, true),
        (0.15, 27.21, -27.07, 90, true),
        (0.14, 30.86, -30.72, 90, true),
        (0.14, 33.51, -33.37, 89, true),
        (0.15, 30.62, -30.48, 89, true),
        (0.15, 26.40, -26.25, 88, true),
        (0.15, 24.68, -24.53, 88, true),
        (0.15, 22.79, -22.64, 88, true),
        (0.15, 31.59, -31.45, 87, true),
        (0.15, 11.30, -11.14, 87, true),
        (0.14, 21.38, -21.23, 87, true),
        (0.13, 55.36, -55.23, 85, true),
        (0.13, 49.72, -49.60, 85, true),
        (0.13, 41.21, -41.08, 84, true),
        (0.14, 32.10, -31.96, 84, true),
        (0.14, 26.61, -26.47, 83, true),
        (0.14, 26.93, -26.79, 83, true),
        (0.14, 27.93, -27.79, 83, true),
        (0.16, 5.00, -4.85, 83, true),
        (0.15, 3.17, -3.02, 82, true),
        (0.15, 11.42, -11.28, 82, true),
        (0.14, 32.17, -32.02, 81, true),
        (0.15, 25.08, -24.93, 81, true),
        (0.15, 5.88, -5.72, 81, true),
        (0.12, 60.93, -60.81, 80, true),
        (20.22, 35.25, -15.03, 80, true),
        (54.50, 54.50, 0.00, 80, true),
        (73.09, 73.09, 0.00, 80, true),
        (69.04, 69.04, 0.00, 80, true),
        (67.60, 67.60, 0.00, 80, true),
        (45.84, 45.84, 0.00, 80, true),
        (51.81, 51.81, 0.00, 80, true),
    ]

    static func index(_ hour: Int, _ minute: Int) -> Int { hour * 60 + minute - first }

    static let records = minutes.enumerated().map { index, value in
        PowerHistoryRecord(time: base + Double(index) * 60, powerIn: value.0, load: value.1, battery: value.2,
                           rated: value.4 ? 140 : nil, percent: value.3, pluggedIn: value.4)
    }

    /// What the app would have read. The two mixed minutes are split at the change: the ring only has their averages.
    static func read(_ index: Int, second: Int) -> Charger.Read {
        let value = minutes[index]
        var (powerIn, load, battery) = (value.0, value.1, value.2)
        if index == Episode.index(23, 13) {
            powerIn = second < 10 ? 26 : 0.15
            battery = powerIn - load
        } else if index == Episode.index(23, 46) {
            powerIn = second < 24 ? 0.15 : second < 28 ? 20 : load
            battery = powerIn - load
        }
        return .reading(Charger.Reading(pluggedIn: value.4, rated: value.4 ? 140 : nil, powerIn: powerIn, load: load,
                                        battery: battery, notCharging: value.4, percent: value.3))
    }
}

private func reading(_ powerIn: Double, _ battery: Double, percent: Int? = 90, rated: Double? = 140) -> Charger.Read {
    .reading(Charger.Reading(pluggedIn: true, rated: rated, powerIn: powerIn, load: powerIn - battery, battery: battery, percent: percent))
}

/// A tracker and a clock.
private final class Feed {
    private var tracker = Charger.Tracker()
    private(set) var now = Date(timeIntervalSince1970: Episode.base)
    private(set) var seen: [Charger.Drain?] = []
    var drain: Charger.Drain? { tracker.drain }

    /// Adds the reading every `step` seconds, for `seconds`.
    @discardableResult func add(_ read: Charger.Read, for seconds: Int, step: Int = 2) -> Charger.Drain? {
        for _ in stride(from: 0, to: seconds, by: step) {
            seen.append(tracker.add(read, at: now).drain)
            now.addTimeInterval(Double(step))
        }
        return drain
    }
}

struct ChargerHoldTests {
    private let held = reading(0.15, -30)
    private let weak = reading(30, -15, rated: 30)
    private let working = reading(50, 0)

    @MainActor @Test(arguments: [2, 10, 30]) func `the recorded episode is calm from the plug in to the end and never warns`(step: Int) {
        final class Clock { var now = Date(timeIntervalSince1970: Episode.base) }
        let clock = Clock(), backend = FakeChargerBackend()
        let controller = Charger.Controller(backend: backend, now: { clock.now })
        var told = 0
        controller.onAlert = { _ in told += 1 }
        var states: [Int: Set<String>] = [:]
        for index in Episode.minutes.indices {
            for second in stride(from: 0, to: 60, by: step) {
                clock.now = Date(timeIntervalSince1970: Episode.base + Double(index * 60 + second))
                backend.next = Episode.read(index, second: second)
                controller.reevaluate()
                #expect(!controller.snapshot.warns && controller.snapshot.advice == nil)
                states[index, default: []].insert("\(controller.snapshot.state)")
            }
        }
        #expect(told == 0)
        for index in Episode.index(23, 15)...Episode.index(23, 45) { #expect(states[index] == ["usingBattery"]) }
        for index in Episode.index(23, 48)...Episode.index(23, 52) { #expect(states[index] == ["chargingPaused(percent: Optional(80))"]) }
    }

    @Test func `a weak charger at its maximum still warns at any charge`() {
        for percent in [50, 75, 100] {
            #expect(Feed().add(reading(30, -15, percent: percent, rated: 30), for: 60) == .notEnough)
        }
        #expect(Feed().add(reading(1.5, -15), for: 60) == .notEnough)
    }

    @Test func `a charger that gives nothing warns under the floor or with an unknown charge`() {
        #expect(Charger.holdFloor == 75 && Charger.idleInput == 1)
        #expect(Feed().add(reading(0.15, -30, percent: 75), for: 60) == .usingBattery)
        #expect(Feed().add(reading(1, -30, percent: 75), for: 60) == .usingBattery)
        #expect(Feed().add(reading(0.15, -30, percent: 74), for: 60) == .noPower)
        #expect(Feed().add(reading(0, -30, percent: nil), for: 60) == .noPower)
        let feed = Feed()
        feed.add(reading(0.15, -30, percent: 75), for: 60)
        #expect(feed.add(reading(0.15, -30, percent: 74), for: 2) == .noPower)
        // It works again: the advice about the cable goes as soon as the charger has given for 20 s.
        #expect(feed.add(working, for: 22) == nil)
    }

    @Test func `little input without a drain says nothing`() {
        // A Mac at rest on a working charger: 0.87 W recorded, and it crosses 1 W.
        let feed = Feed()
        for _ in 0..<30 {
            feed.add(reading(0.87, 0), for: 4)
            feed.add(reading(1.1, 0), for: 4)
        }
        #expect(feed.seen.allSatisfy { $0 == nil })
    }

    @Test func `a missing input is not 0`() {
        let properties: [String: Any] = [
            "ExternalConnected": true, "CurrentCapacity": 90, "PowerTelemetryData": ["BatteryPower": -30000],
        ]
        let missing = Charger.parse(properties)
        #expect(missing == .unavailable)
        #expect(Feed().add(missing, for: 120) == nil)
        let feed = Feed()
        feed.add(weak, for: 60)
        #expect(feed.add(missing, for: 30) == .notEnough)
    }

    @Test(arguments: [2, 30]) func `a plug in with some power first does not warn`(step: Int) {
        let feed = Feed()
        feed.add(reading(26, -10), for: 10, step: step)
        feed.add(held, for: 120, step: step)
        #expect(!feed.seen.contains(.notEnough) && feed.drain == .usingBattery)
        // The battery carries the Mac for a moment before a working charger takes over.
        for ramp in [reading(0, -30), reading(5, -25)] {
            let good = Feed()
            good.add(ramp, for: 6, step: step)
            good.add(working, for: 120, step: step)
            #expect(good.seen.allSatisfy { $0 == nil })
        }
    }

    @Test(arguments: [2, 5, 10, 30]) func `the charger taking over again does not warn`(step: Int) {
        // It takes 10 s, and the readings fall anywhere in them.
        for offset in 0..<step {
            let feed = Feed()
            feed.add(held, for: 120, step: step)
            for second in stride(from: offset, to: 180, by: step) {
                feed.add(second < 6 ? reading(20, -30) : second < 10 ? reading(40, -10) : working, for: step, step: step)
                #expect(feed.drain == (second < 10 ? .usingBattery : nil))
            }
            #expect(!feed.seen.contains(.notEnough))
        }
    }

    @Test func `a jump of the load keeps the calm state`() {
        let feed = Feed()
        feed.add(reading(0.16, -3), for: 60)
        feed.add(reading(0.12, -61), for: 60)
        feed.add(reading(0.16, -3), for: 60)
        #expect(!feed.seen.contains(.notEnough) && feed.drain == .usingBattery)
    }

    @Test(arguments: [2, 30]) func `the battery held and a weak charger follow each other both ways`(step: Int) {
        let feed = Feed()
        feed.add(held, for: 120, step: step)
        #expect(feed.add(weak, for: 90, step: step) == .notEnough)
        #expect(feed.add(held, for: 90, step: step) == .usingBattery)
        #expect(!feed.seen.drop { $0 == nil }.contains(nil))
    }

    @Test func `a charger that keeps coming and going warns after a minute or so`() {
        let feed = Feed()
        for _ in 0..<12 {
            feed.add(reading(0, -30), for: 10)
            feed.add(reading(30, -5), for: 10)
        }
        #expect(feed.drain == .notEnough)
    }

    @Test func `near its maximum waits while the battery is in use`() {
        var tracker = Charger.Tracker()
        var facts = Charger.Facts()
        for second in stride(from: 0, through: 60, by: 2) {
            facts = tracker.add(held, at: Date(timeIntervalSince1970: Double(second)))
        }
        #expect(facts == Charger.Facts(drain: .usingBattery))
    }

    @MainActor @Test func `a dead charger tells once and does not ask for a bigger one`() {
        final class Clock { var now = Date(timeIntervalSince1970: Episode.base) }
        let clock = Clock(), backend = FakeChargerBackend()
        let controller = Charger.Controller(backend: backend, now: { clock.now })
        var told: [Charger.Notice] = []
        controller.onAlert = { told.append($0) }
        backend.next = reading(0.15, -30, percent: 60)
        for _ in 0..<150 {
            controller.reevaluate()
            clock.now.addTimeInterval(2)
        }
        #expect(controller.snapshot.state == .noPower && controller.snapshot.warns && controller.snapshot.advice == nil)
        #expect(told == [Charger.Notice(load: 30, give: 0, advice: nil)])
        #expect(Charger.Words.notice(told[0]) == "The battery drains while the Mac is plugged in. Check the charger, the cable and the port.")
    }

    @Test func `the notification never counts the calm state`() {
        var alert = Charger.Alert()
        let start = Date(timeIntervalSince1970: Episode.base)
        var sent = false
        for second in 0..<600 { sent = alert.step(.usingBattery, armed: true, now: start.addingTimeInterval(Double(second))) || sent }
        // A warning after it has its own 2 minutes, whichever of the two it is.
        sent = alert.step(.noPower, armed: true, now: start.addingTimeInterval(600)) || sent
        sent = alert.step(.notEnough, armed: true, now: start.addingTimeInterval(719)) || sent
        #expect(!sent)
        let last = alert.step(.noPower, armed: true, now: start.addingTimeInterval(720))
        #expect(last)
    }

    @Test func `the card and Overview and the menu bar follow the state`() {
        func model(_ state: Charger.State) -> PanelModel {
            PanelModel.make(
                status: Samples.status(Samples.v2([:])), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now,
                calendar: Samples.utc, charger: Charger.Snapshot(state: state))
        }
        let calm = Charger.Words.verdict(Charger.Snapshot(state: .usingBattery))
        #expect(calm?.text == "macOS is using the battery before the charger (Optimized Battery Charging)." && calm?.tone == .info && calm?.advice == nil)
        #expect(Charger.Words.usedBattery == "macOS uses the battery, plugged in")
        #expect(!model(.usingBattery).menu.charger && model(.usingBattery).statusLine != .chargerNotEnough)
        #expect(!model(.usingBattery).menu.accessibilityLabel.contains("charger"))
        let dead = Charger.Words.verdict(Charger.Snapshot(state: .noPower))
        #expect(dead?.text == "The charger gives no power: the battery is draining." && dead?.tone == .warning)
        #expect(dead?.advice == "Check the charger, the cable and the port.")
        #expect(model(.noPower).menu.charger && model(.noPower).statusLine == .chargerNotEnough)
        #expect(model(.noPower).menu.accessibilityLabel.hasSuffix(". The charger gives no power"))
        #expect(Charger.Words.line(.noPower) == "The charger gives no power: the battery is draining")
        #expect(Charger.Words.line(.notEnough) == "The charger isn’t enough: the battery is draining")
    }
}

struct PowerHistoryHoldTests {
    private typealias Minute = (powerIn: Double?, battery: Double, percent: Int?, pluggedIn: Bool)
    private let held: Minute = (0.15, -30, 90, true)
    private let weak: Minute = (30, -15, 90, true)
    private let mixed: Minute = (4.3, -32, 90, true)
    private let working: Minute = (50, 0, 80, true)
    private let unplugged: Minute = (0, -20, 95, false)

    private func sources(_ minutes: [Minute?]) -> [PowerHistorySeries.Source?] {
        let records = minutes.enumerated().compactMap { index, minute in
            minute.map {
                PowerHistoryRecord(time: Episode.base + Double(index) * 60, powerIn: $0.powerIn, load: 30, battery: $0.battery, rated: 140,
                                   percent: $0.percent, pluggedIn: $0.pluggedIn)
            }
        }
        let now = Date(timeIntervalSince1970: Episode.base + Double(minutes.count) * 60)
        return PowerHistorySeries(range: .hour, now: now, records: records).points.map(\.source)
    }

    @Test func `the recorded episode is one calm stretch with no amber beside it`() {
        let end = Date(timeIntervalSince1970: Episode.records.last!.time)
        let series = PowerHistorySeries(range: .sixHours, now: end, records: Episode.records)
        let calm = Episode.index(23, 13)...Episode.index(23, 46)
        for (index, point) in series.points.enumerated() {
            #expect(point.source != .draining)
            #expect((point.source == .usingBattery) == calm.contains(index))
        }
        let run = series.sourceRun(at: Episode.index(23, 30))
        #expect(run.first.time == series.points[calm.lowerBound].time && run.last.time == series.points[calm.upperBound].time)
        #expect(run.boundary?.time == series.points[calm.upperBound + 1].time)
    }

    @Test func `the episode never shows amber while it is being recorded`() {
        for count in 1...Episode.records.count {
            let records = Array(Episode.records.prefix(count))
            let series = PowerHistorySeries(range: .hour, now: Date(timeIntervalSince1970: records.last!.time), records: records)
            #expect(!series.points.contains { $0.source == .draining })
        }
    }

    @Test func `a weak charger stays amber alone and beside a calm stretch`() {
        #expect(sources([unplugged, weak, weak, weak, working]) == [.battery, .draining, .draining, .draining, .paused])
        #expect(sources([held, held, mixed, weak, weak, held]) == [.usingBattery, .usingBattery, .draining, .draining, .draining, .usingBattery])
        #expect(sources([working, weak, working]) == [.paused, .draining, .paused])
        #expect(sources([unplugged, weak, weak]) == [.battery, .draining, .draining])
    }

    @Test func `the change can fall across two minutes`() {
        #expect(sources([held, mixed, mixed, working]) == [.usingBattery, .usingBattery, .usingBattery, .paused])
        #expect(sources([unplugged, mixed, working]) == [.battery, .pluggedIn, .paused])
        // A gap separates them: nothing says what the minute belongs to.
        #expect(sources([held, nil, mixed, working]) == [.usingBattery, .draining, .paused])
    }

    @Test func `a dead charger under the floor is amber to its last minute`() {
        let dead: Minute = (0.15, -30, 74, true), last: Minute = (4.3, -20, 74, true)
        #expect(sources([dead, dead, last]) == [.draining, .draining, .draining])
        #expect(sources([held, dead]) == [.usingBattery, .draining])
        #expect(sources([(0.15, -30, nil, true)]) == [.draining])
    }

    @Test func `a missing input is not 0`() {
        let missing: Minute = (nil, -30, 90, true)
        #expect(sources([missing, missing, missing]) == [.draining, .draining, .draining])
        #expect(sources([held, missing, missing, missing]) == [.usingBattery, .draining, .draining, .draining])
    }
}
