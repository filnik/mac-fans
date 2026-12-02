import Foundation
import Testing
@testable import FanMonitor

struct HistorySeriesTests {
    /// 2025-12-02 12:00:00 UTC, a Tuesday.
    private let now = Date(timeIntervalSince1970: 1_764_676_800)
    private var end: Double { now.timeIntervalSince1970 }

    private func minute(_ minutesAgo: Double, average: Double = 70, low: Double? = nil, high: Double? = nil, flags: UInt8 = 0, profile: Profile = .moderate) -> TempRecord {
        TempRecord(
            time: end - minutesAgo * 60, average: average, low: low ?? average - 1, high: high ?? average + 1, fans: [2000, 3000],
            targetRpm: 2500, level: 1, profile: profile.index, flags: flags)
    }

    @Test(arguments: [(HistoryRange.sixHours, 180), (.day, 288), (.week, 336)])
    func `the long ranges bin the minutes into 2 and 5 and 30 minutes`(range: HistoryRange, count: Int) {
        let series = HistorySeries.make(range: range, now: now, rings: RingData(), calendar: Samples.utc)
        #expect(series.points.count == count)
        #expect(!series.isRaw && !series.hasData)
        #expect(series.points.allSatisfy { $0.isGap })
        #expect(series.points.first?.from == series.start && series.points.last?.to == now)
    }

    @Test func `a bin averages its minutes and keeps their extremes`() throws {
        let records = [
            minute(29.5, average: 70, low: 66, high: 73), minute(28.5, average: 72, low: 71, high: 90),
            minute(27.5, average: 74), minute(26.5, average: 80), minute(25.5, average: 80), minute(24.5, average: 80), minute(23.5, average: 80),
        ]
        let points = HistorySeries.buckets(records, start: now.addingTimeInterval(-1800), size: 300, count: 6)
        #expect(points.count == 6)
        let first = points[0]
        #expect(first.average == 75.2)
        #expect(first.low == 66 && first.high == 90)
        #expect(first.fans == [2000, 3000])
        #expect(first.control == "Moderate" && first.controlKind == .plain)
        #expect(first.time == now.addingTimeInterval(-1650))
        // Two minutes of five are fewer than half: a gap, as when the Mac slept.
        #expect(points[1].isGap && points[1].average == nil)
        #expect(points[2...].allSatisfy { $0.isGap })
    }

    @Test func `a bin with manual or max cooling minutes says so`() {
        let manual = [minute(4.5, flags: 1), minute(3.5, flags: 1), minute(2.5)]
        let hot = [minute(4.5, flags: 1), minute(3.5, flags: 2), minute(2.5)]
        let start = now.addingTimeInterval(-300)
        #expect(HistorySeries.buckets(manual, start: start, size: 300, count: 1) { _ in 40 }[0].control == "By hand, 40%")
        #expect(HistorySeries.buckets(manual, start: start, size: 300, count: 1)[0].controlKind == .manual)
        #expect(HistorySeries.buckets(hot, start: start, size: 300, count: 1)[0].control == "Max cooling")
    }

    @Test func `six hours with a nap and events`() throws {
        // Awake except from 3 h to 2 h ago; by hand from 60 to 31 minutes ago; one max cooling.
        var temps: [TempRecord] = []
        for ago in stride(from: 359.5, through: 0.5, by: -1) where !(120..<180).contains(ago) {
            temps.append(minute(ago, average: ago == 10.5 ? 104 : 70, high: ago == 10.5 ? 106.5 : nil, flags: (30..<59).contains(ago) ? 1 : 0))
        }
        let events = [
            EventRecord(time: end - 400 * 60, seq: 1, type: 7, arg: 0), EventRecord(time: end - 180 * 60, seq: 2, type: 6, arg: 0),
            EventRecord(time: end - 120 * 60, seq: 3, type: 7, arg: 0), EventRecord(time: end - 60 * 60, seq: 4, type: 1, arg: 40),
            EventRecord(time: end - 30 * 60, seq: 5, type: 2, arg: 0), EventRecord(time: end - 20 * 60, seq: 6, type: 0, arg: 4),
            EventRecord(time: end - 10 * 60, seq: 7, type: 4, arg: 0),
        ]
        let series = HistorySeries.make(
            range: .sixHours, now: now, rings: RingData(temps1m: temps, events: events), calendar: Samples.utc)
        #expect(series.points.count == 180)
        #expect(series.points.filter(\.isGap).count == 30)
        #expect(series.points[89].isGap == false && series.points[90].isGap && series.points[119].isGap && !series.points[120].isGap)
        #expect(series.sleeps == [TimeSpan(from: now.addingTimeInterval(-10_800), to: now.addingTimeInterval(-7200))])
        #expect(series.manual.count == 1)
        #expect(series.maxCooling == [now.addingTimeInterval(-600)])
        #expect(series.profileChanges == [now.addingTimeInterval(-1200)])
        #expect(series.points[160].control == "By hand, 40%")
        #expect(series.stats == [
            HistoryStat(label: "Peak", value: "106.5 °C", detail: "Tue 11:49"),
            HistoryStat(label: "Max cooling", value: "Once", detail: "Tue 11:50"),
            HistoryStat(label: "By hand", value: "29 min", detail: "from 11:00"),
            HistoryStat(label: "Asleep", value: "1 h", detail: "09:00–10:00"),
        ])
        #expect(series.axis.map(\.text) == ["07:00", "09:00", "11:00", "Now"])
        #expect(series.point(at: 0.5)?.isGap == true)
    }

    @Test func `the short ranges draw every 5 s record and break where records are missing`() {
        var temps: [TempRecord] = []
        for seconds in stride(from: 3600.0, through: 0, by: -5) where !(300..<400).contains(seconds) {
            temps.append(TempRecord(
                time: end - seconds, average: 80, low: 82, high: 82, fans: [4000, 4000], targetRpm: 4000, level: 3, profile: 3, flags: 0))
        }
        let rings = RingData(temps5s: temps)
        let ten = HistorySeries.make(range: .tenMinutes, now: now, rings: rings, calendar: Samples.utc)
        #expect(ten.isRaw)
        #expect(ten.points.filter { !$0.isGap }.count == 101)
        #expect(ten.points.filter(\.isGap).count == 1)
        #expect(ten.points.last?.reading == 82 && ten.points.last?.control == "4,000 rpm" && ten.points.last?.controlLabel == "Curve")
        #expect(ten.stats[0] == HistoryStat(label: "Peak", value: "82.0 °C", detail: "at 11:50"))
        #expect(ten.axis.map(\.text) == ["10 min ago", "5 min ago", "Now"])
        let hour = HistorySeries.make(range: .hour, now: now, rings: rings, calendar: Samples.utc)
        #expect(hour.points.filter { !$0.isGap }.count == 701)
        #expect(hour.point(at: 1)?.time == now)
    }

    @Test func `without ring files ten minutes fall back to the app's own samples and the rest is empty`() {
        var memory = History()
        for seconds in stride(from: 300.0, through: 0, by: -5) {
            memory.append(HistorySample(time: now.addingTimeInterval(-seconds), average: 80, reading: 81, fans: [4000, 4000], level: 3))
        }
        let ten = HistorySeries.make(range: .tenMinutes, now: now, rings: RingData(), memory: memory, calendar: Samples.utc)
        #expect(ten.points.count == 61 && ten.hasData)
        #expect(ten.points[0].control == "4,000 rpm")
        #expect(!HistorySeries.make(range: .hour, now: now, rings: RingData(), memory: memory, calendar: Samples.utc).hasData)
    }

    @Test func `the week is labelled by day with a line at each midnight`() {
        let series = HistorySeries.make(range: .week, now: now, rings: RingData(), calendar: Samples.utc)
        #expect(series.axis.map(\.text) == ["Wed", "Thu", "Fri", "Sat", "Sun", "Mon", "Now"])
        #expect(series.midnights.count == 7)
        let day = HistorySeries.make(range: .day, now: now, rings: RingData(), calendar: Samples.utc)
        #expect(day.axis.map(\.text) == ["18:00", "Tue", "06:00", "Now"])
        #expect(day.axis[1].bold)
    }
}

struct ProcessSeriesTests {
    private let now = Date(timeIntervalSince1970: 1_764_676_800)
    private var end: Double { now.timeIntervalSince1970 }

    private func record(_ minutesAgo: Double, other: Double = 1, _ entries: [(String, Double, Int)]) -> ProcRecord {
        ProcRecord(
            time: end - minutesAgo * 60, otherWatts: other, totalWatts: entries.reduce(other) { $0 + $1.1 },
            entries: entries.map { ProcRecord.Entry(name: $0.0, watts: $0.1, cpu: 0, memoryMB: 0, count: $0.2) })
    }

    @Test func `ranks by energy with the peak and the minutes on top`() throws {
        let usage = ProcessRanking.usage([
            record(3, [("java (Gradle daemon)", 12, 1), ("clang", 6, 40)]),
            record(2, [("clang", 9, 85), ("java (Gradle daemon)", 3, 1), ("Xcode", 3, 1)]),
            record(1, [("java (Gradle daemon)", 6, 1), ("clang", 1.5, 2), ("clang", 1.5, 3)]),
        ])
        #expect(usage.map(\.key) == ["java (Gradle daemon)", "clang", "Xcode"])
        let java = usage[0], clang = usage[1]
        #expect(abs(java.energyWh - 21.0 / 60) < 1e-9)
        #expect(java.peakWatts == 12 && java.onTopMinutes == 2 && java.peakCount == 1)
        #expect(abs(clang.energyWh - 18.0 / 60) < 1e-9)
        #expect(clang.peakWatts == 9 && clang.onTopMinutes == 1 && clang.peakCount == 85)
        #expect(usage[2].onTopMinutes == 0)
        #expect(java.name == "java" && java.hint == "Gradle daemon" && java.short == "Gradle daemon")
        #expect(clang.name == "clang ×85" && clang.hint.isEmpty && clang.short == "clang")
        #expect(ProcessRanking.usage([]).isEmpty)
    }

    @Test func `shows the top six and folds the rest into Other`() throws {
        let names = (1...8).map { "p\($0)" }
        let records = (0..<10).map { index in record(Double(index) + 0.5, other: 2, names.enumerated().map { ($1, Double(8 - $0), 1) }) }
        let series = ProcessSeries.make(range: .tenMinutes, now: now, rings: RingData(procs: records), calendar: Samples.utc)
        #expect(series.slots.map { $0?.key } == ["p1", "p2", "p3", "p4", "p5", "p6"])
        #expect(series.table.map(\.name) == ["p1", "p2", "p3", "p4", "p5", "p6", "Other"])
        #expect(series.table[0].energy == "1.3 Wh" && series.table[0].peak == "8.0 W" && series.table[0].onTop == "10 min")
        #expect(series.table[1].onTop == "—")
        // Other: the daemon's 2 W plus p7 and p8 (2 W and 1 W).
        #expect(series.table[6] == ProcessTableRow(slot: nil, name: "Other", hint: "the rest", energy: "0.8 Wh", peak: "5.0 W", onTop: ""))
        #expect(abs(series.totalWh - 38.0 * 10 / 60) < 1e-9)
        #expect(series.bins.count == 10 && series.bins.allSatisfy { $0.hasData })
        #expect(series.bins[0].watts == [8, 7, 6, 5, 4, 3, 5])
        #expect(series.bins[0].total == 38)
        #expect(series.scale.top == 40 && series.scale.step == 10)
    }

    @Test func `a process keeps its colour slot in every range`() {
        // Over the week "old" used the most; in the last hour only "new" and "mid" ran.
        var records = (0..<600).map { record(Double($0) + 120.5, [("old", 10, 1), ("mid", 5, 1)]) }
        records += (0..<60).map { record(Double($0) + 0.5, [("new", 8, 1), ("mid", 2, 1)]) }
        records.sort { $0.time < $1.time }
        let rings = RingData(procs: records)
        let week = ProcessSeries.make(range: .week, now: now, rings: rings, calendar: Samples.utc)
        let hour = ProcessSeries.make(range: .hour, now: now, rings: rings, calendar: Samples.utc)
        #expect(week.slots.prefix(3).map { $0?.key } == ["old", "mid", "new"])
        #expect(hour.slots.prefix(3).map { $0?.key } == [nil, "mid", "new"])
        #expect(hour.table.map(\.name) == ["new", "mid", "Other"])
        #expect(hour.table.map(\.slot) == [2, 1, nil])
    }

    @Test func `bins follow the clock and a bin without half its minutes has no data`() throws {
        let records = (0..<25).map { record(Double($0) + 0.5, [("java", 6, 1)]) }
        let temps = (0..<25).map {
            TempRecord(time: end - (Double($0) + 0.5) * 60, average: 80, low: 79, high: 81, fans: [0, 0], targetRpm: 0, level: 0, profile: 3, flags: 0)
        }
        let events = [EventRecord(time: end - 300, seq: 1, type: 4, arg: 0)]
        let series = ProcessSeries.make(
            range: .hour, now: now, rings: RingData(temps1m: temps, events: events, procs: records), calendar: Samples.utc)
        #expect(series.bins.count == 30)
        #expect(series.bins.allSatisfy { $0.to.timeIntervalSince($0.from) == 120 })
        #expect(series.bins.filter(\.hasData).count == 13)
        #expect(series.bins[29].watts[0] == 6 && series.bins[29].temperature == 80)
        #expect(series.bins.filter(\.maxCooling).count == 1 && series.bins[27].maxCooling)
        #expect(!series.bins[0].hasData && series.bins[0].total == 0)
        #expect(ProcessSeries.make(range: .week, now: now, rings: RingData(), calendar: Samples.utc).bins.count == 42)
        #expect(!ProcessSeries.make(range: .week, now: now, rings: RingData(), calendar: Samples.utc).hasData)
    }

    @Test func `energy and time on top read as in the design`() {
        #expect(Format.energy(0.01) == "—" && Format.energy(3.44) == "3.4 Wh" && Format.energy(42.4) == "42 Wh" && Format.energy(1250) == "1.25 kWh")
        #expect(Format.onTop(minutes: 0) == "—" && Format.onTop(minutes: 42) == "42 min" && Format.onTop(minutes: 210) == "3.5 h")
        #expect(Format.onTop(minutes: 2880) == "2.0 d")
        #expect(Format.memory(bytes: 4_187_593_113) == "3.9 GB" && Format.memory(bytes: 429_916_160) == "410 MB")
        #expect(Format.cpu(612) == "612%" && Format.cpu(99.6) == "99.6%")
        #expect(Format.countdown(3492) == "58:12" && Format.countdown(3600) == "1:00:00")
        #expect(Format.span(minutes: 560) == "9 h 20 min" && Format.span(minutes: 1500) == "1 d 1 h" && Format.span(minutes: 29.4) == "29 min")
    }
}
