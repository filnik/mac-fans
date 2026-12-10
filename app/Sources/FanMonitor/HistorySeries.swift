import Foundation

enum HistoryRange: CaseIterable, Sendable {
    case tenMinutes, hour, sixHours, day, week

    /// The range's segment.
    var label: String {
        switch self {
        case .tenMinutes: Format.minutes(10)
        case .hour: String(localized: "1 h", comment: "Range: one hour, abbreviated")
        case .sixHours: String(localized: "6 h", comment: "Range: six hours, abbreviated")
        case .day: String(localized: "24 h", comment: "Range: 24 hours, abbreviated")
        case .week: String(localized: "7 days", comment: "Range: a week")
        }
    }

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
        case .tenMinutes: String(localized: "last 10 min")
        case .hour: String(localized: "last hour")
        case .sixHours: String(localized: "last 6 hours")
        case .day: String(localized: "last 24 hours")
        case .week: String(localized: "last 7 days")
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
    var controlLabel = String(localized: "Control", comment: "Who drove the fans at a point of History")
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
    /// How many fans the points have between them, two at least.
    var fanCount: Int { max(2, points.map(\.fans.count).max() ?? 0) }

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
        calendar: Calendar = .current, fans: Int = 2, limits: [FanLimits] = []
    ) -> HistorySeries {
        // A record of a Mac with more than two fans has room for ten: the ones this Mac has are shown.
        let shown = max(2, fans)
        let start = now.addingTimeInterval(-range.seconds)
        let window = start.timeIntervalSince1970...now.timeIntervalSince1970
        let events = rings.events.filter { window.contains($0.time) }
        let sleeps = sleepSpans(rings.events, start: start, end: now)
        let percent = ManualPercents(rings.events).percent(at:)

        var points: [HistoryPoint] = []
        let records: [TempRecord]
        if let bucket = range.bucket {
            records = rings.temps1m.filter { window.contains($0.time) }
            points = buckets(records, start: start, size: bucket, count: Int(range.seconds / bucket), percent: percent, fans: shown)
        } else {
            records = rings.temps5s.filter { window.contains($0.time) }
            var last: Double?
            for record in records {
                if let last, record.time - last > 20 { points.append(gap(from: last, to: record.time)) }
                last = record.time
                points.append(rawPoint(record, percent: percent(record.time), fans: shown, limits: limits, live: fallbackCurve))
            }
            if records.isEmpty, range == .tenMinutes {
                points = memory.samples.filter { $0.time >= start && $0.time <= now }.map { sample in
                    HistoryPoint(
                        time: sample.time, from: sample.time, to: sample.time, average: sample.average, reading: sample.reading,
                        fans: sample.fans, controlLabel: String(localized: "Curve"), control: sample.level.map { curveLabel(fallbackCurve, $0) } ?? "—")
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

        let none = String(localized: "None", comment: "History stat: it never happened")
        func times(_ count: Int) -> String { String(localized: "\(count) times", comment: "History stat: how often it happened") }
        let stats = [
            HistoryStat(
                label: String(localized: "Peak"), value: peak.map { Format.temperature($0.value) + " °C" } ?? "—",
                detail: peak.map {
                    range.bucket == nil ? String(localized: "at \(Format.time($0.time, calendar))") : Format.dayTime($0.time, calendar)
                } ?? ""),
            HistoryStat(
                label: String(localized: "Max cooling"),
                value: maxCooling.isEmpty ? none : maxCooling.count == 1 ? String(localized: "Once") : times(maxCooling.count),
                detail: maxCooling.last.map {
                    maxCooling.count > 1 ? String(localized: "last \(Format.dayTime($0, calendar))") : Format.dayTime($0, calendar)
                } ?? ""),
            HistoryStat(
                label: String(localized: "By hand"), value: manual.isEmpty ? none : Format.span(minutes: manual.reduce(0) { $0 + $1.minutes }),
                detail: manual.count > 1 ? times(manual.count)
                    : manual.first.map { String(localized: "from \(Format.time($0.from, calendar))") } ?? ""),
            HistoryStat(
                label: String(localized: "Asleep"), value: sleeps.isEmpty ? none : Format.span(minutes: sleeps.reduce(0) { $0 + $1.minutes }),
                detail: sleeps.count > 1
                    ? times(sleeps.count) : sleeps.first.map { Format.time($0.from, calendar) + "–" + Format.time($0.to, calendar) } ?? ""),
        ]
        return HistorySeries(
            range: range, start: start, end: now, isRaw: range.bucket == nil, points: points, sleeps: sleeps, manual: manual,
            maxCooling: maxCooling, profileChanges: events.filter { $0.kind == .profile }.map { Date(timeIntervalSince1970: $0.time) },
            midnights: range.bucket == nil ? [] : midnights(start: start, end: now, calendar: calendar),
            axis: axis(range, start: start, end: now, calendar: calendar), stats: stats)
    }

    /// One point per bin of per-minute records; a bin with fewer than half of its minutes is a gap.
    static func buckets(
        _ records: [TempRecord], start: Date, size: TimeInterval, count: Int, percent: (Double) -> Int? = { _ in nil }, fans: Int = 2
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
            point.fans = (0..<min(fans, bin.map(\.fans.count).max() ?? 0)).map { fan in
                let speeds = bin.compactMap { $0.fans.indices.contains(fan) ? $0.fans[fan] : nil }
                return speeds.reduce(0, +) / Double(max(speeds.count, 1))
            }
            if bin.contains(where: \.isMaxCooling) {
                (point.control, point.controlKind) = (String(localized: "Max cooling"), .maxCooling)
            } else if bin.contains(where: \.isManual) {
                (point.control, point.controlKind) = (byHand(percent(to.timeIntervalSince1970)), .manual)
            } else {
                point.control = Profile(index: last.profile)?.name ?? "—"
            }
            if bin.allSatisfy(\.isPowerNap) { point.controlLabel = powerNap }
            return point
        }
    }

    /// `limits`: this Mac's fans as the SMC reads them, which the curve's levels follow (PROTOCOL.md, Profiles). `live`:
    /// the curve running now; when fancurve's status gives it, it says each fan's levels on fancurve's own limits.
    private static func rawPoint(
        _ record: TempRecord, percent: Int?, fans: Int, limits: [FanLimits] = [], live: Curve? = nil
    ) -> HistoryPoint {
        let time = Date(timeIntervalSince1970: record.time)
        var point = HistoryPoint(
            time: time, from: time, to: time, average: record.average, reading: record.high ?? record.low, low: record.low,
            high: record.high, fans: Array(record.fans.prefix(fans)))
        let profile = Profile(index: record.profile)
        // In Power Nap the Apple profile runs Moderate's curve.
        if record.isMaxCooling {
            (point.control, point.controlKind) = (String(localized: "Max cooling"), .maxCooling)
        } else if record.isManual {
            (point.control, point.controlKind) = (byHand(percent), .manual)
        } else if let curve = profile?.curve ?? (record.isPowerNap ? Profile.moderate.curve : nil) {
            point.controlLabel = String(localized: "Curve")
            // the target is fan 0's for `level` (not the peak's, when the interval was higher)
            point.control = curveLabel(
                levels(curve, live: live, limits: limits), record.peakLevel, target: record.level == record.peakLevel ? record.targetRpm : nil)
        } else {
            point.control = profile?.name ?? "—"
        }
        if record.isPowerNap { point.controlLabel = powerNap }
        return point
    }

    /// The label of a point recorded in Power Nap, in place of "Curve" or "Control".
    private static var powerNap: String { String(localized: "Power Nap", comment: "Apple's name for DarkWake: the Mac wakes for a moment while it sleeps") }

    /// "By hand, 40%"
    private static func byHand(_ percent: Int?) -> String {
        percent.map { String(localized: "By hand, \($0)%") } ?? String(localized: "By hand")
    }

    /// "4,000 rpm", "3,765–4,300 rpm", "Apple", "Max": the level's speeds on this Mac's fans. `target`, fan 0's in the
    /// record: another speed for that level means a record from before each fan had its own levels (9 Dec 2026), when
    /// every fan ran that one, and that is what it says.
    static func curveLabel(_ curve: Curve, _ level: Int, target: Double? = nil) -> String {
        let speeds = curve.speeds(level)
        guard speeds[0] > 0 else { return curve.label(level) }
        // fan 0's own speed, not the first driven fan's: a fan 0 fancurve does not drive has the curve's (`rpm`), as
        // its target_rpm says (10 Dec 2026)
        let fan0 = curve.speed(fan: 0, level: level) ?? curve.rpm[curve.clamped(level)]
        if let target, target > 0, abs(target - fan0) >= 1 { return Format.speed(target) }
        return PanelModel.speeds(speeds)
    }

    /// A recorded curve's levels on this Mac's fans (10 Dec 2026): fancurve's, from its status (`rpm_fans`, on the last
    /// good limits it keeps), when it is the curve running now; else on the limits the SMC gives, except that a fan
    /// fancurve says it does not drive stays without levels. A curve says which one it is by its thresholds.
    static func levels(_ curve: Curve, live: Curve?, limits: [FanLimits]) -> Curve {
        guard let live, let fans = live.rpmFans else { return curve.scaled(to: limits) }
        if live.thresholds == curve.thresholds { return live }
        let none = FanLimits(minimum: 0, maximum: 0)
        return curve.scaled(to: limits.indices.map { fans.indices.contains($0) && fans[$0] == nil ? none : limits[$0] })
    }

    private static func gap(from: Double, to: Double) -> HistoryPoint {
        let from = Date(timeIntervalSince1970: from), to = Date(timeIntervalSince1970: to)
        return HistoryPoint(time: from.addingTimeInterval(to.timeIntervalSince(from) / 2), from: from, to: to, isGap: true)
    }

    /// Each `sleep` event up to the next `wake`, clipped to the range. A `wake` with arg 1 closes a sleep macOS
    /// announced and never went through with: that span was not a sleep.
    static func sleepSpans(_ events: [EventRecord], start: Date, end: Date) -> [TimeSpan] {
        var spans: [TimeSpan] = []
        var asleep: Double?
        for event in events {
            if event.kind == .sleep {
                asleep = event.time
            } else if event.kind == .wake, let from = asleep {
                asleep = nil
                if event.arg == 1 { continue }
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

    /// "10 min ago"
    static func ago(_ span: String) -> String { String(localized: "\(span) ago", comment: "A time span before now") }

    static func midnights(start: Date, end: Date, calendar: Calendar) -> [Date] {
        hours(start: start, end: end, calendar: calendar).filter { $0.hour == 0 }.map(\.date)
    }

    static func axis(_ range: HistoryRange, start: Date, end: Date, calendar: Calendar) -> [AxisLabel] {
        let now = AxisLabel(
            text: String(localized: "axis.now", defaultValue: "Now", comment: "The right end of a time axis: keep it short"), time: end, anchor: .trailing)
        let middle = start.addingTimeInterval(range.seconds / 2)
        let hours = hours(start: start, end: end, calendar: calendar)
        func far(_ date: Date, _ fromStart: Double, _ fromEnd: Double) -> Bool {
            date.timeIntervalSince(start) >= fromStart * 3600 && end.timeIntervalSince(date) >= fromEnd * 3600
        }
        switch range {
        case .tenMinutes:
            return [AxisLabel(text: ago(Format.minutes(10)), time: start, anchor: .leading), AxisLabel(text: ago(Format.minutes(5)), time: middle), now]
        case .hour:
            return [AxisLabel(text: ago(String(localized: "1 h", comment: "Range: one hour, abbreviated")), time: start, anchor: .leading),
                    AxisLabel(text: ago(Format.minutes(30)), time: middle), now]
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
