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

    var isManual: Bool { flags & 1 != 0 }
    var isMaxCooling: Bool { flags & 2 != 0 }
}

struct EventRecord: Sendable, Equatable {
    enum Kind: UInt16, Sendable {
        case profile, manualOn, manualOff, manualOffMaxCooling, maxCoolingOn, maxCoolingOff, sleep, wake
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

    static var directory: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["FANCURVE_DB"] ?? "/var/db/fancurve", isDirectory: true)
    }

    static func temps5s(in directory: URL = directory) -> [TempRecord] {
        temps(contents(directory, "temps-5s.ring"), magic: "FT5S")
    }
    static func temps1m(in directory: URL = directory) -> [TempRecord] {
        temps(contents(directory, "temps-1m.ring"), magic: "FT1M")
    }
    static func events(in directory: URL = directory) -> [EventRecord] { events(contents(directory, "events.ring")) }
    static func procs(in directory: URL = directory) -> [ProcRecord] { procs(contents(directory, "procs-1m.ring")) }

    /// The largest ring, procs-1m.ring, is about 4 MB.
    private static func contents(_ directory: URL, _ name: String) -> Data? {
        DaemonFile.read(directory.appendingPathComponent(name).path, limit: 8 << 20)
    }

    static func temps(_ data: Data?, magic: String) -> [TempRecord] {
        ordered(records(data, magic: magic, recordSize: 48).map { raw in
            // A record without a valid reading has zeros there.
            TempRecord(
                time: double(raw, 0), average: reading(float(raw, 8)), low: reading(float(raw, 12)), high: reading(float(raw, 16)),
                // the scale of the History grows with the fastest fan: a bad value would make it build millions of ticks
                fans: [float(raw, 20), float(raw, 24)].map { $0.isFinite ? min(max(0, $0), 20_000) : 0 }, targetRpm: float(raw, 28),
                level: Int(raw[32]), profile: Int(raw[33]), flags: raw[34])
        }, by: \.time)
    }

    static func events(_ data: Data?) -> [EventRecord] {
        ordered(records(data, magic: "FTEV", recordSize: 16).map { raw in
            EventRecord(time: double(raw, 0), seq: integer(raw, 8, UInt32.self), type: integer(raw, 12, UInt16.self), arg: integer(raw, 14, UInt16.self))
        }, by: \.time)
    }

    static func procs(_ data: Data?) -> [ProcRecord] {
        ordered(records(data, magic: "FTP1", recordSize: 400).map { raw in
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
        }, by: \.time)
    }

    /// The records in the order they were written, each as its own bytes; empty unless the header and the size add up.
    static func records(_ data: Data?, magic: String, recordSize: Int) -> [[UInt8]] {
        guard let data, data.count >= headerSize else { return [] }
        let bytes = [UInt8](data)
        guard Array(bytes[0..<4]) == Array(magic.utf8), integer(bytes, 4, UInt32.self) == 1,
              integer(bytes, 8, UInt32.self) == UInt32(recordSize) else { return [] }
        let capacity = Int(integer(bytes, 12, UInt32.self)), next = Int(integer(bytes, 16, UInt32.self))
        let count = Int(integer(bytes, 20, UInt32.self))
        guard capacity > 0, capacity <= 1_000_000, next < capacity, count <= capacity,
              bytes.count == headerSize + capacity * recordSize else { return [] }
        let indices = count < capacity ? Array(0..<count) : Array(next..<capacity) + Array(0..<next)
        return indices.map { Array(bytes[(headerSize + $0 * recordSize)..<(headerSize + ($0 + 1) * recordSize)]) }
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
