import Foundation

/// One process over a range of procs-1m.ring.
struct ProcessUsage: Sendable, Equatable {
    /// As the ring names it: the process name, plus " (hint)" when there is one.
    var key: String
    var energyWh = 0.0
    var peakWatts = 0.0
    /// Minutes in which it used more power than any other process.
    var onTopMinutes = 0
    /// The most processes of this name seen in one minute.
    var peakCount = 0

    var name: String { Self.split(key).name + (peakCount > 1 ? " ×\(Format.rpm(Double(peakCount)))" : "") }
    var hint: String { Self.split(key).hint }
    /// What the tooltip calls it.
    var short: String { hint.isEmpty ? Self.split(key).name : hint }

    static func split(_ key: String) -> (name: String, hint: String) {
        guard key.hasSuffix(")"), let open = key.range(of: " (", options: .backwards) else { return (key, "") }
        return (String(key[..<open.lowerBound]), String(key[open.upperBound...].dropLast()))
    }
}

enum ProcessRanking {
    /// Every named process in the records, the one that used the most energy first.
    static func usage(_ records: [ProcRecord]) -> [ProcessUsage] {
        var usage: [String: ProcessUsage] = [:]
        for (index, record) in records.enumerated() {
            let minute = watts(record), hours = Self.hours(records, index)
            for (key, value) in minute {
                var entry = usage[key] ?? ProcessUsage(key: key)
                entry.energyWh += value * hours
                entry.peakWatts = max(entry.peakWatts, value)
                usage[key] = entry
            }
            for entry in record.entries {
                let count = max(usage[entry.name]?.peakCount ?? 0, entry.count)
                usage[entry.name]?.peakCount = count
            }
            if let top = minute.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), top.value > 0 { usage[top.key]?.onTopMinutes += 1 }
        }
        return usage.values.sorted { ($0.energyWh, $1.key) > ($1.energyWh, $0.key) }
    }

    /// The hours `records[index]` covers. The daemon closes a minute at its first 5 s sample past 59.5 s awake, so a
    /// record ends about 61 s after the one before; with none before or a sleep between them it counts as 60 s.
    static func hours(_ records: [ProcRecord], _ index: Int) -> Double {
        let seconds = index > 0 ? records[index].time - records[index - 1].time : 60
        return (seconds > 0 && seconds <= 70 ? seconds : 60) / 3600
    }

    static func watts(_ record: ProcRecord) -> [String: Double] {
        record.entries.reduce(into: [:]) { $0[$1.name, default: 0] += $1.watts }
    }

    static func total(_ record: ProcRecord) -> Double { record.entries.reduce(record.otherWatts) { $0 + $1.watts } }

    /// The six processes the chart shows, each in its colour slot: a process keeps the slot of its rank over all
    /// the records, so it has the same colour in every range.
    static func slots(range: [ProcessUsage], all: [ProcessUsage], count: Int = 6) -> [ProcessUsage?] {
        var slots = [ProcessUsage?](repeating: nil, count: count)
        var waiting: [ProcessUsage] = []
        for usage in range.prefix(count) {
            if let index = all.prefix(count).firstIndex(where: { $0.key == usage.key }) { slots[index] = usage } else { waiting.append(usage) }
        }
        for usage in waiting {
            if let free = slots.firstIndex(where: { $0 == nil }) { slots[free] = usage }
        }
        return slots
    }
}

struct ProcessBin: Sendable, Equatable {
    var from: Date
    var to: Date
    /// Mean watts of each colour slot, then of everything else.
    var watts: [Double] = []
    var temperature: Double?
    var maxCooling = false
    /// False when fewer than half of its minutes were recorded.
    var hasData = false

    var total: Double { watts.reduce(0, +) }
}

struct ProcessTableRow: Sendable, Equatable {
    /// The colour slot, nil for "Other".
    var slot: Int?
    var name: String
    var hint: String
    var energy: String
    var peak: String
    var onTop: String
}

/// Processes over time for one range: stacked power per bin, the chip temperature above, and the table.
struct ProcessSeries: Sendable, Equatable {
    var range: HistoryRange
    var start: Date
    var end: Date
    var slots: [ProcessUsage?]
    var bins: [ProcessBin]
    var table: [ProcessTableRow]
    var totalWh: Double
    var sleeps: [TimeSpan]
    var midnights: [Date]
    var axis: [AxisLabel]

    var hasData: Bool { bins.contains(where: \.hasData) }
    /// The top of the power axis and the distance between its lines.
    var scale: (top: Double, step: Double) {
        let top = max(10, ((bins.map(\.total).max() ?? 0) / 10).rounded(.up) * 10)
        return (top, top <= 40 ? 10 : 20)
    }

    func fraction(_ date: Date) -> Double { date.timeIntervalSince(start) / range.seconds }

    static func make(range: HistoryRange, now: Date, rings: RingData, calendar: Calendar = .current) -> ProcessSeries {
        let start = now.addingTimeInterval(-range.seconds)
        let window = start.timeIntervalSince1970...now.timeIntervalSince1970
        let records = rings.procs.filter { window.contains($0.time) }
        let ranked = ProcessRanking.usage(records)
        let slots = ProcessRanking.slots(range: ranked, all: ProcessRanking.usage(rings.procs))
        let slotOf = Dictionary(uniqueKeysWithValues: slots.enumerated().compactMap { index, usage in usage.map { ($0.key, index) } })

        // Bins start on round wall-clock times, so the first and the last one can be shorter.
        let size = range.processBucket
        let offset = Double(calendar.timeZone.secondsFromGMT(for: now))
        func binIndex(_ time: Double) -> Int { Int(((time + offset) / size).rounded(.down)) }
        let first = binIndex(window.lowerBound)
        var bins = (first...binIndex(window.upperBound - 0.001)).map { index in
            ProcessBin(
                from: max(start, Date(timeIntervalSince1970: Double(index) * size - offset)),
                to: min(now, Date(timeIntervalSince1970: Double(index + 1) * size - offset)),
                watts: [Double](repeating: 0, count: slots.count + 1))
        }
        var counts = [Int](repeating: 0, count: bins.count)
        var other = ProcessUsage(key: "Other")
        var totalWh = 0.0
        for (position, record) in records.enumerated() {
            var stack = [Double](repeating: 0, count: slots.count + 1)
            for (key, value) in ProcessRanking.watts(record) { stack[slotOf[key] ?? slots.count] += value }
            stack[slots.count] += record.otherWatts
            let hours = ProcessRanking.hours(records, position)
            other.energyWh += stack[slots.count] * hours
            other.peakWatts = max(other.peakWatts, stack[slots.count])
            totalWh += ProcessRanking.total(record) * hours
            // A record closes its minute: file it under the middle of that minute.
            let index = binIndex(record.time - 30) - first
            guard bins.indices.contains(index) else { continue }
            counts[index] += 1
            for slot in stack.indices { bins[index].watts[slot] += stack[slot] }
        }
        var temperatures = [(sum: Double, count: Int)](repeating: (0, 0), count: bins.count)
        for record in rings.temps1m where window.contains(record.time) {
            let index = binIndex(record.time - 30) - first
            if let average = record.average, bins.indices.contains(index) {
                temperatures[index] = (temperatures[index].sum + average, temperatures[index].count + 1)
            }
        }
        for index in bins.indices {
            let minutes = bins[index].to.timeIntervalSince(bins[index].from) / 60
            bins[index].hasData = counts[index] > 0 && Double(counts[index]) >= (minutes / 2).rounded(.down)
            bins[index].watts = bins[index].hasData ? bins[index].watts.map { $0 / Double(counts[index]) } : bins[index].watts.map { _ in 0 }
            if temperatures[index].count > 0 { bins[index].temperature = temperatures[index].sum / Double(temperatures[index].count) }
            bins[index].maxCooling = rings.events.contains {
                $0.kind == .maxCoolingOn && bins[index].from.timeIntervalSince1970 <= $0.time && $0.time < bins[index].to.timeIntervalSince1970
            }
        }

        var table = slots.enumerated().compactMap { index, usage in usage.map { (index, $0) } }
            .sorted { $0.1.energyWh > $1.1.energyWh }
            .map { index, usage in
                ProcessTableRow(
                    slot: index, name: usage.name, hint: usage.hint, energy: Format.energy(usage.energyWh),
                    peak: usage.peakWatts < 0.05 ? "—" : Format.watts(usage.peakWatts), onTop: Format.onTop(minutes: usage.onTopMinutes))
            }
        if !records.isEmpty {
            table.append(ProcessTableRow(
                slot: nil, name: String(localized: "Other", comment: "Every process not shown by name"),
                hint: String(localized: "the rest", comment: "Next to Other: every process not shown by name"), energy: Format.energy(other.energyWh),
                peak: other.peakWatts < 0.05 ? "—" : Format.watts(other.peakWatts), onTop: ""))
        }
        return ProcessSeries(
            range: range, start: start, end: now, slots: slots, bins: bins, table: table, totalWh: totalWh,
            sleeps: HistorySeries.sleepSpans(rings.events, start: start, end: now),
            midnights: range.bucket == nil ? [] : HistorySeries.midnights(start: start, end: now, calendar: calendar),
            axis: HistorySeries.axis(range, start: start, end: now, calendar: calendar))
    }
}
