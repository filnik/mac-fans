import Foundation
import Testing
@testable import FanMonitor

struct PowerHistorySeriesTests {
    private static let base = 1_800_000_000

    private func sample(_ minute: Int, _ percent: Int?, delivery: Double? = 10, draw: Double? = 15,
                        battery: Double? = -5, pluggedIn: Bool? = true) -> PowerHistoryRecord {
        PowerHistoryRecord(time: Double(Self.base + minute * 60), powerIn: delivery, load: draw, battery: battery,
                           rated: nil, percent: percent, pluggedIn: pluggedIn)
    }

    private func series(_ records: [PowerHistoryRecord], range: HistoryRange = .tenMinutes, end: Int = 10,
                        events: [EventRecord] = []) -> PowerHistorySeries {
        PowerHistorySeries(range: range, now: Date(timeIntervalSince1970: Double(Self.base + end * 60)), records: records, events: events)
    }

    @Test func `negative delivery and draw clamp to zero and unplugged power stays on the baseline`() {
        let chart = series([
            sample(0, 0, delivery: -3, draw: -1), sample(1, 100, delivery: nil, draw: 4, pluggedIn: false),
            sample(2, nil, delivery: nil, draw: nil, battery: nil, pluggedIn: nil)
        ])
        #expect(chart.points.map(\.delivery) == [0, 0, nil])
        #expect(chart.points.map(\.draw) == [0, 4, nil])
        #expect(chart.points.map(\.charge) == [0, 100, nil])
        #expect(chart.points.map(\.source) == [.draining, .battery, nil])
        #expect(chart.latestIndex == 1)
    }

    @Test func `plugged in only a loss past the drain threshold drains and a smaller one counts as 0 W`() {
        #expect(Charger.Tracker.drain == -1)
        let chart = series([
            sample(0, 50, battery: -0.2), sample(1, 50, battery: -1.5), sample(2, 50, battery: Charger.Tracker.drain),
            sample(3, 100, battery: -0.2), sample(4, 50, battery: -0.2, pluggedIn: false)
        ])
        #expect(chart.points.map(\.source) == [.paused, .draining, .paused, .pluggedIn, .battery])
        #expect(chart.points.map(\.battery) == [0, -1.5, 0, 0, -0.2])
    }

    @Test func `the aligned readout breaks during sleep and for unreadable minutes`() {
        let before = sample(0, 86), after = sample(4, 80)
        let chart = series(
            [before, after, sample(5, nil, delivery: nil, draw: nil, battery: nil, pluggedIn: nil), sample(6, nil)],
            events: [
                EventRecord(time: before.time + 60, seq: 1, type: EventRecord.Kind.sleep.rawValue, arg: 0),
                EventRecord(time: after.time, seq: 2, type: EventRecord.Kind.wake.rawValue, arg: 0)
            ])
        #expect(chart.index(at: 0.02) == 0)
        #expect(chart.index(at: 0.2) == nil)
        #expect(chart.sleep(at: chart.time(at: 0.2)) != nil)
        #expect(chart.index(at: 0.42) == 1)
        #expect(chart.index(at: 0.5) == nil)
        #expect(chart.sleep(at: chart.time(at: 0.5)) == nil)
        #expect(chart.index(at: 0.6) == 3)
        #expect(chart.points[3].draw == 15)
        #expect(chart.points[3].charge == nil)
        #expect(!chart.points[1].follows(chart.points[0]))
    }

    @Test func `drain and recovery measure contiguous percentages`() {
        let chart = series([sample(0, 86), sample(1, 71), sample(2, 60), sample(3, 80), sample(6, 90), sample(7, 85)])
        #expect(chart.summary.drain?.amount == 26)
        #expect(chart.summary.recovery?.amount == 20)
        #expect(chart.summary.recovery?.elapsed == 60)
        #expect(chart.summary.net == -1)
        #expect(chart.recordedSpan?.from == chart.points.first?.time)
        #expect(chart.recordedSpan?.to == chart.points.last?.time)
    }

    @Test func `rates and totals stop at missing percentages or timestamps`() {
        let chart = series([sample(0, 86), sample(1, 85), sample(2, nil), sample(3, 80), sample(6, 60), sample(9, 70)])
        #expect(chart.summary.drain?.amount == 1)
        #expect(chart.summary.recovery == nil)
        #expect(chart.summary.net == -16)
        #expect(chart.sourceRun(at: 1).first.time == chart.points[0].time)
        #expect(chart.sourceRun(at: 1).last.time == chart.points[3].time)
        #expect(chart.sourceRun(at: 3).first.time == chart.points[0].time)
        #expect(!chart.sourceRun(at: 3).hasPercent)
        #expect(chart.sourceRun(at: 3).last.time == chart.points[3].time)
        #expect(chart.sourceRun(at: 3).boundary == nil)
    }

    @Test func `adjacent samples give a source transition`() {
        let chart = series([
            sample(0, 71), sample(1, 69), sample(2, 60, battery: 62),
            sample(5, 80, battery: 0), sample(6, 79, battery: -10, pluggedIn: false)
        ])
        #expect(chart.sourceRun(at: 0).boundary?.time == chart.points[2].time)
        #expect(chart.sourceRun(at: 2).boundary == nil)
        #expect(chart.sourceRun(at: 3).boundary?.time == chart.points[4].time)
        #expect(chart.sourceRun(at: 4).boundary == nil)
    }

    @Test func `the chart filters the range and omits the span when coverage is complete`() {
        let chart = series((-1...11).map { sample($0, 80) })
        #expect(chart.points.count == 11)
        #expect(chart.sourceRun(at: 0).first.record.time == sample(-1, 80).time)
        #expect(chart.sourceRun(at: 0).hasPercent)
        #expect(chart.recordedSpan == nil)
        #expect(chart.summary.net == 0)
        #expect(chart.summary.drain == nil)
        #expect(!series([sample(11, 80)]).hasData)
    }

    @Test func `recovery stops when the original level returns`() {
        let chart = series([sample(0, 82), sample(1, 75), sample(2, 81), sample(3, 85), sample(4, 90)])
        #expect(chart.summary.drain?.amount == 7)
        #expect(chart.summary.recovery?.amount == 7)
        #expect(chart.summary.recovery?.elapsed == 120)
        #expect(chart.summary.net == 8)
    }
}
