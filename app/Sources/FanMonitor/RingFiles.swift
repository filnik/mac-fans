import Foundation

/// One record of temps-5s.ring or temps-1m.ring.
struct TempRecord: Sendable, Equatable {
    var time: Double
    var average: Double?
    var low: Double?
    var high: Double?
    var fans: [Double]
    var targetRpm: Double
    var level: Int
    var profile: Int
    var flags: UInt8
    /// The highest `level` of the interval; 0 in the records of the daemons from before it.
    var levelMax = 0

    var isManual: Bool { flags & 1 != 0 }
    var isMaxCooling: Bool { flags & 2 != 0 }
    /// Recorded in Power Nap (DarkWake).
    var isPowerNap: Bool { flags & 16 != 0 }
    /// The highest level of the interval: a minute that touched the maximum and ended lower still says so.
    var peakLevel: Int { max(level, levelMax) }
}

/// One record of fans-5s.ring or fans-1m.ring, which only the Macs with more than two fans have: the rpm of fans 0 to 9.
struct FanRecord: Sendable, Equatable {
    var time: Double
    var rpm: [Double]
}

struct EventRecord: Sendable, Equatable {
    enum Kind: UInt16, Sendable {
        case profile, manualOn, manualOff, manualOffMaxCooling, maxCoolingOn, maxCoolingOff, sleep, wake, quietOn, quietOff
    }
    var time: Double
    var seq: UInt32
    var type: UInt16
    var arg: UInt16

    var kind: Kind? { Kind(rawValue: type) }
}

/// One minute of procs-1m.ring: the top processes by power, and everything else as one number.
struct ProcRecord: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var name: String
        var watts: Double
        var cpu: Double
        var memoryMB: Double
        var count: Int
    }
    var time: Double
    var otherWatts: Double
    var totalWatts: Double
    var entries: [Entry]
}

/// One minute of power-1m.ring. Power values are in watts and the battery value is signed.
struct PowerHistoryRecord: Sendable, Equatable {
    var time: Double
    var powerIn: Double?
    var load: Double?
    var battery: Double?
    var rated: Double?
    var percent: Int?
    var pluggedIn: Bool?
    var afterClockStep = false
}

enum PowerHistoryLoad: Sendable, Equatable {
    case loading, ready([PowerHistoryRecord]), failed
}

/// What the app reads from /var/db/fancurve. Empty arrays mean "no data".
struct RingData: Sendable, Equatable {
    var temps5s: [TempRecord] = [] { didSet { revision &+= 1 } }
    var temps1m: [TempRecord] = [] { didSet { revision &+= 1 } }
    var events: [EventRecord] = [] { didSet { revision &+= 1 } }
    var procs: [ProcRecord] = [] { didSet { revision &+= 1 } }
    /// Goes up whenever a file is read again, so views can tell new data from the same data.
    var revision = 0
}

enum DaemonFile {
    /// At most `limit` bytes of a file fancurve writes: nil when it is missing, unreadable or longer.
    static func read(_ path: String, limit: Int) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}

/// The fixed-size ring files of PROTOCOL.md. Anything unexpected in a file reads as no records.
enum RingFile {
    static let headerSize = 32
    static let powerName = "power-1m.ring"
    static let powerCapacity = 10_080
    static let powerRecordSize = 32

    static var directory: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["FANCURVE_DB"] ?? "/var/db/fancurve", isDirectory: true)
    }

    /// The whole file, with the fans ring where there is one. The panel reads through `RingReader` instead.
    static func temps5s(in directory: URL = directory) -> [TempRecord] {
        merged(temps(contents(directory, "temps-5s.ring"), magic: "FT5S"), fans: fans(contents(directory, "fans-5s.ring"), magic: "FF5S"))
    }
    static func temps1m(in directory: URL = directory) -> [TempRecord] {
        merged(temps(contents(directory, "temps-1m.ring"), magic: "FT1M"), fans: fans(contents(directory, "fans-1m.ring"), magic: "FF1M"))
    }
    static func events(in directory: URL = directory) -> [EventRecord] { events(contents(directory, "events.ring")) }
    static func procs(in directory: URL = directory) -> [ProcRecord] { procs(contents(directory, "procs-1m.ring")) }

    /// The largest ring, procs-1m.ring, is about 4 MB.
    private static func contents(_ directory: URL, _ name: String) -> Data? {
        DaemonFile.read(directory.appendingPathComponent(name).path, limit: 8 << 20)
    }

    static func temps(_ data: Data?, magic: String) -> [TempRecord] {
        ordered(records(data, magic: magic, recordSize: 48).map(temp), by: \.time)
    }
    static func events(_ data: Data?) -> [EventRecord] { ordered(records(data, magic: "FTEV", recordSize: 16).map(event), by: \.time) }
    static func procs(_ data: Data?) -> [ProcRecord] { ordered(records(data, magic: "FTP1", recordSize: 400).map(proc), by: \.time) }
    static func fans(_ data: Data?, magic: String) -> [FanRecord] {
        ordered(records(data, magic: magic, recordSize: 48).map(fan), by: \.time)
    }

    /// The scale of the History grows with the fastest fan: a bad value would make it build millions of ticks.
    private static func rpm(_ value: Double) -> Double { value.isFinite ? min(max(0, value), 20_000) : 0 }

    @Sendable static func temp(_ raw: [UInt8]) -> TempRecord {
        // A record without a valid reading has zeros there.
        TempRecord(
            time: double(raw, 0), average: reading(float(raw, 8)), low: reading(float(raw, 12)), high: reading(float(raw, 16)),
            fans: [rpm(float(raw, 20)), rpm(float(raw, 24))], targetRpm: float(raw, 28),
            level: Int(raw[32]), profile: Int(raw[33]), flags: raw[34], levelMax: Int(raw[35]))
    }

    @Sendable static func fan(_ raw: [UInt8]) -> FanRecord {
        FanRecord(time: double(raw, 0), rpm: (0..<10).map { rpm(float(raw, 8 + $0 * 4)) })
    }

    @Sendable static func event(_ raw: [UInt8]) -> EventRecord {
        EventRecord(time: double(raw, 0), seq: integer(raw, 8, UInt32.self), type: integer(raw, 12, UInt16.self), arg: integer(raw, 14, UInt16.self))
    }

    @Sendable static func proc(_ raw: [UInt8]) -> ProcRecord {
        let entries = (0..<8).compactMap { index -> ProcRecord.Entry? in
            let at = 16 + index * 48
            let name = String(decoding: raw[at..<at + 32].prefix { $0 != 0 }, as: UTF8.self)
            let watts = float(raw, at + 32)
            guard !name.isEmpty, watts.isFinite else { return nil }
            return ProcRecord.Entry(
                name: name, watts: max(0, watts), cpu: finite(float(raw, at + 36)) ?? 0,
                memoryMB: finite(float(raw, at + 40)) ?? 0, count: Int(integer(raw, at + 44, UInt16.self)))
        }
        return ProcRecord(
            time: double(raw, 0), otherWatts: max(0, finite(float(raw, 8)) ?? 0), totalWatts: max(0, finite(float(raw, 12)) ?? 0),
            entries: entries)
    }

    @Sendable static func power(_ raw: [UInt8]) -> PowerHistoryRecord {
        // A missing value is independent of every other series. Reconstructed powers can reach ±1,000 W.
        func watts(_ offset: Int) -> Double? {
            let value = float(raw, offset)
            return (-1000...1000).contains(value) ? value : nil
        }
        let plug: Bool? = raw[25] == 0 ? false : raw[25] == 1 ? true : nil
        let rated = float(raw, 20)
        return PowerHistoryRecord(time: double(raw, 0), powerIn: plug == false ? 0 : watts(8), load: watts(12),
                                  battery: watts(16), rated: rated > 0 && rated <= 500 ? rated : nil,
                                  percent: raw[24] <= 100 ? Int(raw[24]) : nil, pluggedIn: plug)
    }

    /// Each temps record takes the rpm of every fan from the fans record written with it (the same `time`), where
    /// there is one: only the Macs with more than two fans have them. Both are in time order.
    static func merged(_ temps: [TempRecord], fans: [FanRecord]) -> [TempRecord] {
        guard !fans.isEmpty else { return temps }
        var merged = temps, index = 0
        for at in merged.indices {
            while index < fans.count, fans[index].time < merged[at].time { index += 1 }
            if index < fans.count, fans[index].time == merged[at].time { merged[at].fans = fans[index].rpm }
        }
        return merged
    }

    /// The capacity, where the next record goes and how many there are; nil unless the header is this ring's and adds up.
    static func header(_ bytes: [UInt8], magic: String, recordSize: Int) -> (capacity: Int, next: Int, count: Int)? {
        guard bytes.count >= headerSize, Array(bytes[0..<4]) == Array(magic.utf8), integer(bytes, 4, UInt32.self) == 1,
              integer(bytes, 8, UInt32.self) == UInt32(recordSize) else { return nil }
        let capacity = Int(integer(bytes, 12, UInt32.self)), next = Int(integer(bytes, 16, UInt32.self))
        let count = Int(integer(bytes, 20, UInt32.self))
        guard capacity > 0, capacity <= 1_000_000, next < capacity, count <= capacity else { return nil }
        return (capacity, next, count)
    }

    /// The slots that hold records, oldest first.
    static func slots(capacity: Int, next: Int, count: Int) -> [Int] {
        count < capacity ? Array(0..<count) : Array(next..<capacity) + Array(0..<next)
    }

    /// The records in the order they were written, each as its own bytes; empty unless the header and the size add up.
    static func records(_ data: Data?, magic: String, recordSize: Int) -> [[UInt8]] {
        guard let data, data.count >= headerSize else { return [] }
        let bytes = [UInt8](data)
        guard let (capacity, next, count) = header(bytes, magic: magic, recordSize: recordSize),
              bytes.count == headerSize + capacity * recordSize else { return [] }
        return slots(capacity: capacity, next: next, count: count)
            .map { Array(bytes[(headerSize + $0 * recordSize)..<(headerSize + ($0 + 1) * recordSize)]) }
    }

    /// Prefer the newest writes where the clock went backwards. Mark the seam so readers cannot treat
    /// adjacent minutes from before and after the step as one continuous interval.
    @Sendable static func powerTimeline(_ written: [PowerHistoryRecord]) -> [PowerHistoryRecord] {
        var timeline: [PowerHistoryRecord] = []
        timeline.reserveCapacity(written.count)
        for var record in written where record.time.isFinite && record.time > 0 {
            while let last = timeline.last, last.time >= record.time {
                timeline.removeLast()
                record.afterClockStep = true
            }
            timeline.append(record)
        }
        return timeline
    }

    /// Drops empty slots, then keeps the longest run of records whose time moves forward: a record caught mid-write
    /// or stamped by a wrong clock goes, the others stay.
    static func ordered<Record>(_ records: [Record], by time: (Record) -> Double) -> [Record] {
        let valid = records.filter { time($0).isFinite && time($0) > 0 }
        // tails[k] is the index of the smallest last time of an increasing run of length k + 1.
        var tails: [Int] = [], previous = [Int?](repeating: nil, count: valid.count)
        for index in valid.indices {
            let value = time(valid[index])
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if time(valid[tails[middle]]) < value { low = middle + 1 } else { high = middle }
            }
            previous[index] = low > 0 ? tails[low - 1] : nil
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var kept: [Record] = []
        var cursor = tails.last
        while let index = cursor {
            kept.append(valid[index])
            cursor = previous[index]
        }
        return kept.reversed()
    }

    private static func integer<T: FixedWidthInteger>(_ bytes: [UInt8], _ offset: Int, _: T.Type) -> T {
        T(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }
    private static func float(_ bytes: [UInt8], _ offset: Int) -> Double {
        Double(Float(bitPattern: integer(bytes, offset, UInt32.self)))
    }
    private static func double(_ bytes: [UInt8], _ offset: Int) -> Double {
        Double(bitPattern: integer(bytes, offset, UInt64.self))
    }
    private static func finite(_ value: Double) -> Double? { value.isFinite ? value : nil }
    /// fancurve keeps only readings between 10 and 130 °C; anything past 200 is not a temperature.
    private static func reading(_ value: Double) -> Double? { value.isFinite && value > 0 && value < 200 ? value : nil }
}

/// A ring file read again by its new records only. The header says where the next record goes and how many there
/// are, so a read takes the 32 bytes of the header, the newest record it remembers and the records written since.
/// The whole file is read when there is nothing to go by: the first time, a new file, another capacity, fewer
/// records than before, or a ring written all the way round since the last read (the remembered record is gone).
struct RingTail<Record: Sendable>: Sendable {
    let name: String
    let magic: String
    let recordSize: Int
    let expectedCapacity: Int?
    let decode: @Sendable ([UInt8]) -> Record
    let time: @Sendable (Record) -> Double
    private let order: @Sendable ([Record]) -> [Record]

    private struct Seen: Sendable {
        var device: dev_t
        var inode: ino_t
        var capacity: Int
        var next: Int
        var count: Int
        /// The bytes of the newest record.
        var last: [UInt8]
    }
    private var seen: Seen?
    /// Every record in the order written, including entries omitted from the time-ordered view.
    private var written: [Record] = []
    /// `records` is `written` as it is: every time is after the one before.
    private var increasing = true
    /// The records in time order, with invalid or superseded entries omitted.
    private(set) var records: [Record] = []
    enum ReadStatus { case ready, missing, failed }
    private(set) var status = ReadStatus.missing
    /// How many times the whole file was read; the tests and the benchmark read it.
    private(set) var fullReads = 0

    init(_ name: String, magic: String, recordSize: Int, capacity: Int? = nil, decode: @escaping @Sendable ([UInt8]) -> Record,
         time: @escaping @Sendable (Record) -> Double, order: (@Sendable ([Record]) -> [Record])? = nil) {
        (self.name, self.magic, self.recordSize, self.decode, self.time) = (name, magic, recordSize, decode, time)
        expectedCapacity = capacity
        self.order = order ?? { RingFile.ordered($0, by: time) }
    }

    /// True when `records` changed.
    mutating func read(in directory: URL = RingFile.directory) -> Bool {
        let file = open(directory.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { return forget(errno == ENOENT ? .missing : .failed) }
        defer { close(file) }
        var info = stat()
        // The largest ring, procs-1m.ring, is about 4 MB.
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let top = Self.bytes(file, at: 0, count: RingFile.headerSize),
              let header = RingFile.header(top, magic: magic, recordSize: recordSize), header.capacity * recordSize <= 8 << 20,
              expectedCapacity == nil || header.capacity == expectedCapacity,
              header.count == header.capacity || header.next == header.count,
              Int(info.st_size) == RingFile.headerSize + header.capacity * recordSize else { return forget(.failed) }
        status = .ready
        let (capacity, next, count) = header
        /// `howMany` records from slot `from` on, around the end of the file.
        func slots(_ from: Int, _ howMany: Int) -> [[UInt8]]? {
            let first = min(howMany, capacity - from)
            guard let head = Self.bytes(file, at: RingFile.headerSize + from * recordSize, count: first * recordSize),
                  let tail = Self.bytes(file, at: RingFile.headerSize, count: (howMany - first) * recordSize) else { return nil }
            let all = head + tail
            return (0..<howMany).map { Array(all[($0 * recordSize)..<(($0 + 1) * recordSize)]) }
        }
        if let seen, seen.device == info.st_dev, seen.inode == info.st_ino, seen.capacity == capacity, count >= seen.count,
           count == capacity || next == count {
            // Not full: the records are slots 0..<count. Full: `next` has moved on by the records written.
            let added = seen.count == capacity ? (next - seen.next + capacity) % capacity
                : count < capacity ? count - seen.count : capacity - seen.count + next
            let remembered = seen.count == 0 || slots((seen.next + capacity - 1) % capacity, 1)?.first == seen.last
            if remembered, added == 0 { return false }
            if remembered, added < capacity, let fresh = slots(seen.next, added), let last = fresh.last {
                append(fresh.map(decode), count: count)
                self.seen = Seen(device: info.st_dev, inode: info.st_ino, capacity: capacity, next: next, count: count, last: last)
                return true
            }
        }
        fullReads += 1
        guard let body = Self.bytes(file, at: RingFile.headerSize, count: capacity * recordSize) else { return forget(.failed) }
        let raw = RingFile.slots(capacity: capacity, next: next, count: count).map { Array(body[($0 * recordSize)..<(($0 + 1) * recordSize)]) }
        written = raw.map(decode)
        records = order(written)
        increasing = records.count == written.count
        seen = Seen(device: info.st_dev, inode: info.st_ino, capacity: capacity, next: next, count: count, last: raw.last ?? [])
        return true
    }

    /// The new records go after the ones held, and the oldest make room once the ring is full.
    private mutating func append(_ fresh: [Record], count: Int) {
        var previous = written.last.map(time) ?? 0, inOrder = increasing
        for record in fresh where inOrder {
            let at = time(record)
            inOrder = at.isFinite && at > previous
            previous = at
        }
        written.append(contentsOf: fresh)
        if written.count > count { written.removeFirst(written.count - count) }
        if inOrder {
            records = written
        } else {
            // A record out of order, or an empty one: sorted out again as a whole read does, until it leaves the ring.
            records = order(written)
            increasing = records.count == written.count
        }
    }

    /// Nothing readable: no records, and the next read starts from the whole file.
    private mutating func forget(_ status: ReadStatus) -> Bool {
        self.status = status
        let had = !records.isEmpty
        (seen, written, records, increasing) = (nil, [], [], true)
        return had
    }

    private static func bytes(_ file: Int32, at offset: Int, count: Int) -> [UInt8]? {
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        let got = bytes.withUnsafeMutableBytes { pread(file, $0.baseAddress, count, off_t(offset)) }
        return got == count ? bytes : nil
    }
}

protocol MonitorRings: Sendable {
    func short(in directory: URL) async -> (temps: [TempRecord]?, events: [EventRecord]?)
    func long(in directory: URL) async -> (temps: [TempRecord]?, procs: [ProcRecord]?)
    func power(in directory: URL) async -> PowerHistoryLoad
}

/// The ring files as the panel reads them: each one again by its new records only, off the main thread.
actor RingReader: MonitorRings {
    private var temps5s = RingTail("temps-5s.ring", magic: "FT5S", recordSize: 48, decode: RingFile.temp, time: \.time)
    private var fans5s = RingTail("fans-5s.ring", magic: "FF5S", recordSize: 48, decode: RingFile.fan, time: \.time)
    private var temps1m = RingTail("temps-1m.ring", magic: "FT1M", recordSize: 48, decode: RingFile.temp, time: \.time)
    private var fans1m = RingTail("fans-1m.ring", magic: "FF1M", recordSize: 48, decode: RingFile.fan, time: \.time)
    private var events = RingTail("events.ring", magic: "FTEV", recordSize: 16, decode: RingFile.event, time: \.time)
    private var procs = RingTail("procs-1m.ring", magic: "FTP1", recordSize: 400, decode: RingFile.proc, time: \.time)

    private var powerHistory = RingTail(RingFile.powerName, magic: "FP1M", recordSize: RingFile.powerRecordSize,
                                        capacity: RingFile.powerCapacity, decode: RingFile.power, time: \.time,
                                        order: RingFile.powerTimeline)

    /// A missing file is normal before the first sample, or with an older service.
    func power(in directory: URL = RingFile.directory) -> PowerHistoryLoad {
        _ = powerHistory.read(in: directory)
        return powerHistory.status == .failed ? .failed : .ready(powerHistory.records)
    }

    /// The 5 s records and the events; nil for what has not changed since the last read.
    func short(in directory: URL = RingFile.directory) -> (temps: [TempRecord]?, events: [EventRecord]?) {
        // Both, always: `||` would skip the second read.
        let changed = [temps5s.read(in: directory), fans5s.read(in: directory)].contains(true)
        return (changed ? RingFile.merged(temps5s.records, fans: fans5s.records) : nil, events.read(in: directory) ? events.records : nil)
    }

    /// The per-minute records of the week.
    func long(in directory: URL = RingFile.directory) -> (temps: [TempRecord]?, procs: [ProcRecord]?) {
        let changed = [temps1m.read(in: directory), fans1m.read(in: directory)].contains(true)
        return (changed ? RingFile.merged(temps1m.records, fans: fans1m.records) : nil, procs.read(in: directory) ? procs.records : nil)
    }
}
