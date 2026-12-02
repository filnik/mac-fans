import Foundation

enum HistoryRange: String, CaseIterable, Sendable {
    case tenMinutes = "10 min", hour = "1 h", sixHours = "6 h", day = "24 h", week = "7 days"

    var seconds: TimeInterval {
        switch self {
        case .tenMinutes: 600
        case .hour: 3600
        case .sixHours: 21_600
        case .day: 86_400
        case .week: 604_800
        }
    }

    /// History bins the per-minute records of the longer ranges; the two short ones draw every 5 s record.
    var bucket: TimeInterval? {
        switch self {
        case .tenMinutes, .hour: nil
        case .sixHours: 120
        case .day: 300
        case .week: 1800
        }
    }

    /// One bar of Processes over time.
    var processBucket: TimeInterval {
        switch self {
        case .tenMinutes: 60
        case .hour: 120
        case .sixHours: 600
        case .day: 1800
        case .week: 14_400
        }
    }

    var title: String {
        switch self {
        case .tenMinutes: "last 10 min"
        case .hour: "last hour"
        case .sixHours: "last 6 hours"
        case .day: "last 24 hours"
        case .week: "last 7 days"
        }
    }
}

struct TimeSpan: Sendable, Equatable {
    var from: Date
    var to: Date
    var minutes: Double { to.timeIntervalSince(from) / 60 }
    func contains(_ date: Date) -> Bool { date >= from && date < to }
}

struct AxisLabel: Sendable, Equatable {
    enum Anchor: Sendable { case leading, center, trailing }
    var text: String
    var time: Date
    var anchor: Anchor = .center
    var bold = false
}

struct HistoryPoint: Sendable, Equatable {
    enum Control: Sendable { case plain, manual, maxCooling }
    var time: Date
    var from: Date
    var to: Date
    var average: Double?
    var reading: Double?
    var low: Double?
    var high: Double?
    var fans: [Double] = []
    /// "Curve" for a raw point of a curve profile, "Control" otherwise.
    var controlLabel = "Control"
    var control = ""
    var controlKind = Control.plain
    /// Nothing was recorded here: the Mac was asleep, or fancurve wasn't running.
    var isGap = false
}

/// The percent each manual_on event set, to find the one in force at a time without scanning every event.
struct ManualPercents: Sendable {
    private let events: [(time: Double, percent: Int)]

    init(_ events: [EventRecord]) {
        self.events = events.filter { $0.kind == .manualOn }.map { ($0.time, Int($0.arg)) }
    }

    /// The last manual_on at or before `time`; the events are in time order.
    func percent(at time: Double) -> Int? {
        var low = 0, high = events.count
        while low < high {
            let middle = (low + high) / 2
            if events[middle].time <= time { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? events[low - 1].percent : nil
    }
}

struct HistoryStat: Sendable, Equatable {
    var label: String
    var value: String
    var detail: String
}

/// What History draws for one range, from the ring files (or, for 10 minutes, from the app's own samples).
struct HistorySeries: Sendable, Equatable {
    var range: HistoryRange
    var start: Date
    var end: Date
    var isRaw: Bool
    var points: [HistoryPoint]
    var sleeps: [TimeSpan]
    var manual: [TimeSpan]
    var maxCooling: [Date]
    var profileChanges: [Date]
    var midnights: [Date]
    var axis: [AxisLabel]
    var stats: [HistoryStat]

    var hasData: Bool { points.contains { !$0.isGap } }

    func fraction(_ date: Date) -> Double { date.timeIntervalSince(start) / range.seconds }

    func point(at fraction: Double) -> HistoryPoint? {
        let date = start.addingTimeInterval(fraction * range.seconds)
        guard isRaw else { return points.first { date >= $0.from && date < $0.to } ?? points.last }
        // The points are in time order: the nearest recorded one is next to where the date would go.
        var low = 0, high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].time < date { low = middle + 1 } else { high = middle }
        }
        let after = points[low...].first { !$0.isGap }
        let before = points[..<low].last { !$0.isGap }
        guard let before else { return after }
        guard let after else { return before }
        return date.timeIntervalSince(before.time) <= after.time.timeIntervalSince(date) ? before : after
    }

    static func make(
        range: HistoryRange, now: Date, rings: RingData, memory: History = History(), fallbackCurve: Curve = .standard,
        calendar: Calendar = .current
    ) -> HistorySeries {
        let start = now.addingTimeInterval(-range.seconds)
        let window = start.timeIntervalSince1970...now.timeIntervalSince1970
        let events = rings.events.filter { window.contains($0.time) }
        let sleeps = sleepSpans(rings.events, start: start, end: now)
        let percent = ManualPercents(rings.events).percent(at:)

        var points: [HistoryPoint] = []
        let records: [TempRecord]
        if let bucket = range.bucket {
            records = rings.temps1m.filter { window.contains($0.time) }
            points = buckets(records, start: start, size: bucket, count: Int(range.seconds / bucket), percent: percent)
        } else {
            records = rings.temps5s.filter { window.contains($0.time) }
            var last: Double?
            for record in records {
                if let last, record.time - last > 20 { points.append(gap(from: last, to: record.time)) }
                last = record.time
                points.append(rawPoint(record, percent: percent(record.time)))
            }
            if records.isEmpty, range == .tenMinutes {
                points = memory.samples.filter { $0.time >= start && $0.time <= now }.map { sample in
                    var control = "—"
                    if let level = sample.level {
                        control = fallbackCurve.label(level) + (fallbackCurve.rpm[fallbackCurve.clamped(level)] > 0 ? " rpm" : "")
                    }
                    return HistoryPoint(
                        time: sample.time, from: sample.time, to: sample.time, average: sample.average, reading: sample.reading,
                        fans: sample.fans, controlLabel: "Curve", control: control)
                }
            }
        }

        let step = range.bucket == nil ? 5.0 : 60.0
        let manual = runs(records.filter(\.isManual).map(\.time), step: step).map {
            TimeSpan(from: max(start, Date(timeIntervalSince1970: $0.lowerBound - step)), to: Date(timeIntervalSince1970: $0.upperBound))
        }
        let maxCooling = events.filter { $0.kind == .maxCoolingOn }.map { Date(timeIntervalSince1970: $0.time) }
        var peak: (value: Double, time: Date)?
        for record in records {
            if let high = record.high ?? record.average, high > peak?.value ?? -.infinity {
                peak = (high, Date(timeIntervalSince1970: record.time))
            }
        }
        for point in points where records.isEmpty {
            if let value = point.reading ?? point.average, value > peak?.value ?? -.infinity { peak = (value, point.time) }
        }

        func times(_ count: Int) -> String { count == 0 ? "None" : count == 1 ? "Once" : "\(count) times" }
        let stats = [
            HistoryStat(
                label: "Peak", value: peak.map { Format.temperature($0.value) + " °C" } ?? "—",
                detail: peak.map { range.bucket == nil ? "at " + Format.time($0.time, calendar) : Format.dayTime($0.time, calendar) } ?? ""),
            HistoryStat(
                label: "Max cooling", value: times(maxCooling.count),
                detail: maxCooling.last.map { (maxCooling.count > 1 ? "last " : "") + Format.dayTime($0, calendar) } ?? ""),
            HistoryStat(
                label: "By hand", value: manual.isEmpty ? "None" : Format.span(minutes: manual.reduce(0) { $0 + $1.minutes }),
                detail: manual.count > 1 ? "\(manual.count) times" : manual.first.map { "from " + Format.time($0.from, calendar) } ?? ""),
            HistoryStat(
                label: "Asleep", value: sleeps.isEmpty ? "None" : Format.span(minutes: sleeps.reduce(0) { $0 + $1.minutes }),
                detail: sleeps.count > 1
                    ? "\(sleeps.count) times" : sleeps.first.map { Format.time($0.from, calendar) + "–" + Format.time($0.to, calendar) } ?? ""),
        ]
        return HistorySeries(
            range: range, start: start, end: now, isRaw: range.bucket == nil, points: points, sleeps: sleeps, manual: manual,
            maxCooling: maxCooling, profileChanges: events.filter { $0.kind == .profile }.map { Date(timeIntervalSince1970: $0.time) },
            midnights: range.bucket == nil ? [] : midnights(start: start, end: now, calendar: calendar),
            axis: axis(range, start: start, end: now, calendar: calendar), stats: stats)
    }

    /// One point per bin of per-minute records; a bin with fewer than half of its minutes is a gap.
    static func buckets(
        _ records: [TempRecord], start: Date, size: TimeInterval, count: Int, percent: (Double) -> Int? = { _ in nil }
    ) -> [HistoryPoint] {
        var bins = [[TempRecord]](repeating: [], count: max(count, 0))
        for record in records {
            let index = Int(((record.time - start.timeIntervalSince1970) / size).rounded(.down))
            if bins.indices.contains(index) { bins[index].append(record) }
        }
        return bins.enumerated().map { index, bin in
            let from = start.addingTimeInterval(Double(index) * size), to = from.addingTimeInterval(size)
            var point = HistoryPoint(time: from.addingTimeInterval(size / 2), from: from, to: to, isGap: true)
            let averages = bin.compactMap(\.average)
            guard Double(bin.count) >= size / 60 / 2, !averages.isEmpty, let last = bin.last else { return point }
            point.isGap = false
            point.average = averages.reduce(0, +) / Double(averages.count)
            point.low = bin.compactMap { $0.low ?? $0.average }.min()
            point.high = bin.compactMap { $0.high ?? $0.average }.max()
            point.fans = (0..<2).map { fan in bin.reduce(0) { $0 + $1.fans[fan] } / Double(bin.count) }
            if bin.contains(where: \.isMaxCooling) {
                (point.control, point.controlKind) = ("Max cooling", .maxCooling)
            } else if bin.contains(where: \.isManual) {
                (point.control, point.controlKind) = ("By hand" + (percent(to.timeIntervalSince1970).map { ", \($0)%" } ?? ""), .manual)
            } else {
                point.control = Profile(index: last.profile)?.name ?? "—"
            }
            return point
        }
    }

    private static func rawPoint(_ record: TempRecord, percent: Int?) -> HistoryPoint {
        let time = Date(timeIntervalSince1970: record.time)
        var point = HistoryPoint(
            time: time, from: time, to: time, average: record.average, reading: record.high ?? record.low, low: record.low,
            high: record.high, fans: record.fans)
        let profile = Profile(index: record.profile)
        if record.isMaxCooling {
            (point.control, point.controlKind) = ("Max cooling", .maxCooling)
        } else if record.isManual {
            (point.control, point.controlKind) = ("By hand" + (percent.map { ", \($0)%" } ?? ""), .manual)
        } else if let curve = profile?.curve {
            point.controlLabel = "Curve"
            point.control = curve.label(record.level) + (curve.rpm[curve.clamped(record.level)] > 0 ? " rpm" : "")
        } else {
            point.control = profile?.name ?? "—"
        }
        return point
    }

    private static func gap(from: Double, to: Double) -> HistoryPoint {
        let from = Date(timeIntervalSince1970: from), to = Date(timeIntervalSince1970: to)
        return HistoryPoint(time: from.addingTimeInterval(to.timeIntervalSince(from) / 2), from: from, to: to, isGap: true)
    }

    /// Each `sleep` event up to the next `wake`, clipped to the range.
    static func sleepSpans(_ events: [EventRecord], start: Date, end: Date) -> [TimeSpan] {
        var spans: [TimeSpan] = []
        var asleep: Double?
        for event in events {
            if event.kind == .sleep {
                asleep = event.time
            } else if event.kind == .wake, let from = asleep {
                asleep = nil
                let span = TimeSpan(from: max(start, Date(timeIntervalSince1970: from)), to: min(end, Date(timeIntervalSince1970: event.time)))
                if span.to > span.from { spans.append(span) }
            }
        }
        return spans
    }

    /// Runs of times no more than 2.5 steps apart.
    private static func runs(_ times: [Double], step: Double) -> [ClosedRange<Double>] {
        var runs: [ClosedRange<Double>] = []
        for time in times {
            if let last = runs.last, time - last.upperBound <= step * 2.5 {
                runs[runs.count - 1] = last.lowerBound...time
            } else {
                runs.append(time...time)
            }
        }
        return runs
    }

    /// Every whole hour inside the range, with its hour of the day.
    private static func hours(start: Date, end: Date, calendar: Calendar) -> [(date: Date, hour: Int)] {
        guard var date = calendar.dateInterval(of: .hour, for: start)?.end else { return [] }
        var hours: [(Date, Int)] = []
        while date < end {
            hours.append((date, calendar.component(.hour, from: date)))
            date = date.addingTimeInterval(3600)
        }
        return hours
    }

    static func midnights(start: Date, end: Date, calendar: Calendar) -> [Date] {
        hours(start: start, end: end, calendar: calendar).filter { $0.hour == 0 }.map(\.date)
    }

    static func axis(_ range: HistoryRange, start: Date, end: Date, calendar: Calendar) -> [AxisLabel] {
        let now = AxisLabel(text: "Now", time: end, anchor: .trailing)
        let middle = start.addingTimeInterval(range.seconds / 2)
        let hours = hours(start: start, end: end, calendar: calendar)
        func far(_ date: Date, _ fromStart: Double, _ fromEnd: Double) -> Bool {
            date.timeIntervalSince(start) >= fromStart * 3600 && end.timeIntervalSince(date) >= fromEnd * 3600
        }
        switch range {
        case .tenMinutes:
            return [AxisLabel(text: "10 min ago", time: start, anchor: .leading), AxisLabel(text: "5 min ago", time: middle), now]
        case .hour:
            return [AxisLabel(text: "1 h ago", time: start, anchor: .leading), AxisLabel(text: "30 min ago", time: middle), now]
        case .sixHours:
            // Every other hour, counted back from the last whole one.
            let last = hours.last?.hour ?? 0
            return hours.filter { ($0.hour - last) % 2 == 0 && far($0.date, 0.4, 0.9) }
                .map { AxisLabel(text: Format.time($0.date, calendar), time: $0.date) } + [now]
        case .day:
            return hours.filter { $0.hour % 6 == 0 && far($0.date, 1.5, 3.5) }.map {
                $0.hour == 0
                    ? AxisLabel(text: Format.weekday($0.date, calendar), time: $0.date, bold: true)
                    : AxisLabel(text: Format.time($0.date, calendar), time: $0.date)
            } + [now]
        case .week:
            return hours.filter { $0.hour == 12 && far($0.date, 8, 20) }
                .map { AxisLabel(text: Format.weekday($0.date, calendar), time: $0.date) } + [now]
        }
    }
}
