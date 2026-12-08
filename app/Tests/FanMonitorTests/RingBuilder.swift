import Foundation
@testable import FanMonitor

/// Writes ring files the way PROTOCOL.md lays them out.
enum RingBuilder {
    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    static func bytes(_ value: Float) -> [UInt8] { bytes(value.bitPattern) }
    static func bytes(_ value: Double) -> [UInt8] { bytes(value.bitPattern) }

    /// Records go into the ring in order, wrapping over the oldest once it is full.
    static func file(magic: String, recordSize: Int, capacity: Int, records: [[UInt8]], version: UInt32 = 1) -> Data {
        var slots = [[UInt8]](repeating: [UInt8](repeating: 0, count: recordSize), count: capacity)
        for (index, record) in records.enumerated() { slots[index % capacity] = record }
        let header = Array(magic.utf8) + bytes(version) + bytes(UInt32(recordSize)) + bytes(UInt32(capacity))
            + bytes(UInt32(records.count % capacity)) + bytes(UInt32(min(records.count, capacity))) + [UInt8](repeating: 0, count: 8)
        return Data(header + slots.flatMap(\.self))
    }

    static func temp(
        _ time: Double, average: Float = 70, low: Float? = nil, high: Float? = nil, rpm: (Float, Float) = (2500, 2500),
        target: Float = 2500, level: UInt8 = 1, profile: Profile = .moderate, flags: UInt8 = 0, levelMax: UInt8 = 0
    ) -> [UInt8] {
        bytes(time) + bytes(average) + bytes(low ?? average - 1) + bytes(high ?? average + 1) + bytes(rpm.0) + bytes(rpm.1)
            + bytes(target) + [level, UInt8(profile.index), flags, levelMax] + [UInt8](repeating: 0, count: 12)
    }

    static func event(_ time: Double, seq: UInt32, _ kind: EventRecord.Kind, arg: UInt16 = 0) -> [UInt8] {
        bytes(time) + bytes(seq) + bytes(kind.rawValue) + bytes(arg)
    }

    static func proc(_ time: Double, other: Float = 1, _ entries: [(name: String, watts: Float, count: UInt16)]) -> [UInt8] {
        var record = bytes(time) + bytes(other) + bytes(entries.reduce(other) { $0 + $1.watts })
        for index in 0..<8 {
            guard index < entries.count else {
                record += [UInt8](repeating: 0, count: 48)
                continue
            }
            let name = Array(entries[index].name.utf8.prefix(31))
            // Three statements, not one: Xcode 26.3's compiler gives up on the whole chain.
            record += name + [UInt8](repeating: 0, count: 32 - name.count)
            record += bytes(entries[index].watts) + bytes(Float(50)) + bytes(Float(512))
            record += bytes(entries[index].count) + [0, 0]
        }
        return record
    }

    static func temps(_ records: [[UInt8]], capacity: Int = 720, magic: String = "FT5S") -> Data {
        file(magic: magic, recordSize: 48, capacity: capacity, records: records)
    }
}
