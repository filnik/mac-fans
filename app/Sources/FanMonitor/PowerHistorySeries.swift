import Foundation

/// Minute records share one timeline. Missing fields break only the affected trace.
struct PowerHistorySeries: Sendable {
    enum Source: Sendable, Equatable {
        case battery, draining, charging, paused, pluggedIn
        /// Plugged in with a charger that gives nothing, at a charge where macOS may do it on purpose. Not a warning.
        case usingBattery
    }

    struct Point: Sendable {
        let record: PowerHistoryRecord
        /// The minute's own, unless `settle` found it to be the edge of what is beside it.
        fileprivate(set) var source: Source?

        init(record: PowerHistoryRecord) {
            self.record = record
            source = ownSource
        }

        var time: Date { Date(timeIntervalSince1970: record.time) }
        var delivery: Double? { record.pluggedIn == false ? 0 : record.powerIn.map { max(0, $0) } }
        var draw: Double? { record.load.map { max(0, $0) } }
        var charge: Double? { record.percent.map(Double.init) }
        /// Plugged in, a loss that the Power card doesn't call a drain counts as 0 W.
        var battery: Double? {
            record.battery.map { record.pluggedIn == true && $0 < 0 && $0 >= Charger.Tracker.drain ? 0 : $0 }
        }

        /// The charger gave nothing. A minute without its power is not one.
        var isIdle: Bool { record.powerIn.map { $0 <= Charger.idleInput } == true }

        private var ownSource: Source? {
            guard let pluggedIn = record.pluggedIn else { return nil }
            guard pluggedIn else { return .battery }
            switch battery {
            case let watts? where watts < 0:
                return isIdle && Charger.idleDrain(percent: record.percent) == .usingBattery ? .usingBattery : .draining
            case let watts? where watts > 0: return .charging
            case 0? where record.percent != 100: return .paused
            default: return .pluggedIn
            }
        }

        var isReadable: Bool {
            delivery != nil || draw != nil || charge != nil || record.battery != nil
        }

        func follows(_ older: Point) -> Bool {
            let age = record.time - older.record.time
            return !record.afterClockStep && age > 0 && age <= PowerHistorySeries.step
        }
    }

    struct SourceRun: Sendable {
        var first: Point
        var last: Point
        var hasPercent: Bool
        /// The first reading of the next contiguous source, when the transition was observed.
        var boundary: Point?
    }

    struct Summary: Sendable {
        struct Drain: Sendable {
            var from: Int
            var to: Int
            var lowAt: Date
            var amount: Int { from - to }
        }

        struct Recovery: Sendable {
            var amount: Int
            var elapsed: TimeInterval
        }

        var from: Int?
        var to: Int?
        var drain: Drain?
        var recovery: Recovery?
        var net: Int? {
            guard let from, let to else { return nil }
            return to - from
        }
    }

    static let step: TimeInterval = 60
    /// The charger takes over within seconds, which can fall across two minute records.
    static let edge = 2

    /// Identifies this cached result for SwiftUI's canvas equality.
    let id = UUID()
    let start: Date
    let end: Date
    let points: [Point]
    let axis: [AxisLabel]
    let sleeps: [TimeSpan]
    let summary: Summary
    let recordedSpan: TimeSpan?
    let latestIndex: Int?
    let wattsTop: Double
    let chargeBottom: Double
    private let sourceRuns: [SourceRun]

    init(range: HistoryRange, now: Date, records: [PowerHistoryRecord], events: [EventRecord] = [], calendar: Calendar = .current) {
        let start = now.addingTimeInterval(-range.seconds)
        self.start = start
        end = now
        let first = start.timeIntervalSince1970, last = now.timeIntervalSince1970
        let eligible = Self.settle(records.prefix { $0.time <= last }.map(Point.init))
        self.points = Array(eligible.drop { $0.record.time < first })
        sourceRuns = Self.runs(eligible)
        // The helper treats the end as exclusive. Include the current whole hour in the six-hour tick pattern.
        axis = HistorySeries.axis(range, start: start, end: now.addingTimeInterval(1), calendar: calendar).map {
            var label = $0
            if label.anchor == .trailing { label.time = now }
            return label
        }
        sleeps = HistorySeries.sleepSpans(events, start: start, end: now)
        summary = Self.summarize(self.points)

        latestIndex = self.points.lastIndex { $0.isReadable }
        if let latestIndex, let firstIndex = self.points.firstIndex(where: { $0.isReadable }) {
            let from = self.points[firstIndex].time, to = self.points[latestIndex].time
            let count = self.points[firstIndex...latestIndex].lazy.filter { $0.isReadable }.count
            let partial = from.timeIntervalSince(start) >= Self.step || now.timeIntervalSince(to) >= Self.step
                || to.timeIntervalSince(from) > Double(count - 1) * Self.step
            recordedSpan = partial ? TimeSpan(from: from, to: to) : nil
        } else {
            recordedSpan = nil
        }

        let peak = self.points.reduce(0) { max($0, $1.delivery ?? 0, $1.draw ?? 0) }
        wattsTop = [20, 40, 60, 80, 100, 150, 200, 300, 400, 500, 1000].first { $0 >= peak * 1.1 } ?? 1000
        let low = self.points.compactMap(\.charge).min() ?? 100
        chargeBottom = max(0, min(50, floor((low - 5) / 25) * 25))
    }

    var hasData: Bool { latestIndex != nil }

    func fraction(_ date: Date) -> Double { date.timeIntervalSince(start) / end.timeIntervalSince(start) }
    func time(at fraction: Double) -> Date { start.addingTimeInterval(end.timeIntervalSince(start) * fraction) }
    func sleep(at date: Date) -> TimeSpan? { sleeps.first { $0.contains(date) } }

    /// The nearest sample within half a minute, so sleeping and unreadable intervals keep their missing readouts.
    func index(at fraction: Double) -> Int? {
        let date = time(at: fraction)
        guard sleep(at: date) == nil else { return nil }
        let seconds = date.timeIntervalSince1970
        var low = 0, high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].record.time < seconds { low = middle + 1 } else { high = middle }
        }
        let index = [low - 1, low].filter(points.indices.contains).min {
            abs(points[$0].record.time - seconds) < abs(points[$1].record.time - seconds)
        }
        guard let index, abs(points[index].record.time - seconds) <= Self.step / 2, points[index].isReadable else { return nil }
        return index
    }

    /// Includes earlier retained minutes of a source interval, even before the selected range.
    func sourceRun(at index: Int) -> SourceRun {
        let point = points[index]
        var low = 0, high = sourceRuns.count
        while low < high {
            let middle = (low + high) / 2
            if sourceRuns[middle].last.record.time < point.record.time { low = middle + 1 } else { high = middle }
        }
        var run = sourceRuns[low]
        if low + 1 < sourceRuns.count {
            let next = sourceRuns[low + 1].first
            if next.follows(run.last), next.source != nil, next.source != run.last.source {
                run.boundary = next
            }
        }
        return run
    }

    /// A minute in which the charger started or stopped giving averages both: a drain with some power, as a weak charger's.
    /// Up to `edge` of them beside a stretch on the battery belong to it, and a single one after a plug-in is no drain yet.
    private static func settle(_ own: [Point]) -> [Point] {
        var points = own
        var start = 0
        while start < points.count {
            guard points[start].source == .draining else { start += 1; continue }
            var end = start + 1
            while end < points.count, points[end].source == .draining, points[end].follows(points[end - 1]) { end += 1 }
            if end - start <= edge, !points[start..<end].contains(where: \.isIdle) {
                let older = start > 0 && points[start].follows(points[start - 1]) ? points[start - 1].source : nil
                let newer = end < points.count && points[end].follows(points[end - 1]) ? points[end].source : nil
                if older == .usingBattery || newer == .usingBattery {
                    for index in start..<end { points[index].source = .usingBattery }
                } else if older == .battery, end - start == 1 {
                    points[start].source = .pluggedIn
                }
            }
            start = end
        }
        return points
    }

    /// Keep a source interval through a percent-only gap, but mark it ineligible for a rate.
    private static func runs(_ points: [Point]) -> [SourceRun] {
        var runs: [SourceRun] = []
        for point in points {
            if let last = runs.last, last.last.isReadable, point.isReadable,
               point.follows(last.last), point.source == last.last.source {
                runs[runs.count - 1].last = point
                runs[runs.count - 1].hasPercent = last.hasPercent && point.charge != nil
            } else {
                runs.append(SourceRun(first: point, last: point, hasPercent: point.charge != nil))
            }
        }
        return runs
    }

    /// Find the largest observed charge drop within a run. Look for its recovery only until the first missing
    /// percent or minute. Net compares the endpoints of the selected range, independent of the intervening gaps.
    private static func summarize(_ points: [Point]) -> Summary {
        var summary = Summary()
        var peak: Int?, troughIndex: Int?, previous: Point?
        for (index, point) in points.enumerated() {
            guard let percent = point.record.percent else {
                peak = nil
                previous = nil
                continue
            }
            summary.from = summary.from ?? percent
            summary.to = percent
            if let previous, !point.follows(previous) { peak = nil }
            let top = max(peak ?? percent, percent)
            let drain = Summary.Drain(from: top, to: percent, lowAt: point.time)
            if drain.amount > (summary.drain?.amount ?? 0) {
                summary.drain = drain
                troughIndex = index
            }
            peak = top
            previous = point
        }
        if let troughIndex, let drain = summary.drain {
            for index in points.indices.dropFirst(troughIndex + 1) {
                let point = points[index]
                guard point.follows(points[index - 1]), let percent = point.record.percent else { break }
                let recovered = min(drain.amount, percent - drain.to)
                if recovered > (summary.recovery?.amount ?? 0) {
                    summary.recovery = Summary.Recovery(amount: recovered, elapsed: point.time.timeIntervalSince(points[troughIndex].time))
                }
                if recovered == drain.amount { break }
            }
        }
        return summary
    }
}
