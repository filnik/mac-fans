import Foundation
import Testing
@testable import FanMonitor

/// A ring file in a folder of its own, rewritten as fancurve would have left it after `count` records.
private struct Folder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ring-tail-\(UUID().uuidString)", isDirectory: true)

    init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    func remove() { try? FileManager.default.removeItem(at: url) }

    /// In place, as fancurve writes: the file stays the same file.
    func write(_ data: Data, _ name: String = "temps-5s.ring") {
        let file = url.appendingPathComponent(name)
        if let handle = try? FileHandle(forWritingTo: file) {
            try? handle.truncate(atOffset: 0)
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    func temps(_ count: Int, capacity: Int, from start: Double = 1000) -> Data {
        RingBuilder.temps((0..<count).map { RingBuilder.temp(start + Double($0) * 5, average: Float(60 + $0 % 20)) }, capacity: capacity)
    }
}

/// `#expect` takes no mutating call: the tail sits in a box.
private final class Tail {
    private var ring = RingTail("temps-5s.ring", magic: "FT5S", recordSize: 48, decode: RingFile.temp, time: \.time)
    var records: [TempRecord] { ring.records }
    var fullReads: Int { ring.fullReads }
    func read(_ folder: Folder) -> Bool { ring.read(in: folder.url) }
}

struct RingTailTests {
    @Test func `only the new records are read and the records are those of a whole read`() {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        // The same five records again: nothing changed, nothing to redraw.
        for (count, changed) in [(3, true), (5, true), (5, false), (8, true)] {
            let data = folder.temps(count, capacity: 8)
            folder.write(data)
            #expect(ring.read(folder) == changed, "at \(count)")
            #expect(ring.records == RingFile.temps(data, magic: "FT5S"), "at \(count)")
        }
        #expect(ring.fullReads == 1)
        #expect(!ring.read(folder))
    }

    @Test func `a ring that fills up and goes round its end is still read by its new records`() {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        // 3 of 4, then full with `next` at 2, then round the end to 1, then one more.
        for count in [3, 6, 9, 10] {
            let data = folder.temps(count, capacity: 4)
            folder.write(data)
            #expect(ring.read(folder))
            #expect(ring.records == RingFile.temps(data, magic: "FT5S"), "at \(count)")
            let times: [Double] = (count - min(count, 4)..<count).map { 1000 + Double($0) * 5 }  // typed: Xcode 26.3
            #expect(ring.records.map(\.time) == times, "at \(count)")
        }
        #expect(ring.fullReads == 1)
    }

    @Test func `a ring written all the way round since the last read is read whole`() {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        // A whole lap leaves `next` where it was, and a lap and one looks like one new record.
        for (count, whole) in [(6, 1), (10, 2), (15, 3), (16, 3)] {
            let data = folder.temps(count, capacity: 4)
            folder.write(data)
            #expect(ring.read(folder))
            #expect(ring.records == RingFile.temps(data, magic: "FT5S"), "at \(count)")
            #expect(ring.fullReads == whole, "at \(count)")
        }
    }

    @Test func `a ring emptied or started again is read whole and then by its new records`() {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        folder.write(folder.temps(6, capacity: 8))
        #expect(ring.read(folder) && ring.records.count == 6)
        // Emptied in place: fewer records than before.
        folder.write(folder.temps(0, capacity: 8))
        #expect(ring.read(folder) && ring.records.isEmpty && ring.fullReads == 2)
        folder.write(folder.temps(2, capacity: 8, from: 5000))
        #expect(ring.read(folder) && ring.records.map(\.time) == [5000, 5005] && ring.fullReads == 2)
        // Started again and already longer than what was read: the record remembered is not there any more.
        let restarted = folder.temps(5, capacity: 8, from: 9000)
        folder.write(restarted)
        #expect(ring.read(folder) && ring.records == RingFile.temps(restarted, magic: "FT5S") && ring.fullReads == 3)
    }

    @Test func `a new file and another capacity and a missing or damaged file start from the whole file`() throws {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        let file = folder.url.appendingPathComponent("temps-5s.ring")
        folder.write(folder.temps(3, capacity: 8))
        #expect(ring.read(folder) && ring.fullReads == 1)
        // Replaced by another file with one record more.
        try folder.temps(4, capacity: 8).write(to: file, options: .atomic)
        #expect(ring.read(folder) && ring.records.count == 4 && ring.fullReads == 2)
        // The same records in a larger ring, as the daemon does when the ring grows.
        folder.write(folder.temps(4, capacity: 16))
        #expect(ring.read(folder) && ring.records.count == 4 && ring.fullReads == 3)
        // Cut short: nothing readable, and nothing kept from before.
        folder.write(folder.temps(4, capacity: 16).dropLast(10))
        #expect(ring.read(folder) && ring.records.isEmpty)
        #expect(!ring.read(folder))
        try FileManager.default.removeItem(at: file)
        #expect(!ring.read(folder) && ring.records.isEmpty)
        folder.write(folder.temps(5, capacity: 16))
        #expect(ring.read(folder) && ring.records.count == 5 && ring.fullReads == 4)
    }

    @Test func `a record written before its header is read once the header counts it`() {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        folder.write(folder.temps(5, capacity: 4))
        #expect(ring.read(folder))
        // The sixth record is in its slot, the header still says five.
        var torn = folder.temps(6, capacity: 4)
        torn.replaceSubrange(0..<32, with: folder.temps(5, capacity: 4).prefix(32))
        folder.write(torn)
        #expect(!ring.read(folder))
        #expect(ring.records.map(\.time) == [1005, 1010, 1015, 1020])
        folder.write(folder.temps(6, capacity: 4))
        #expect(ring.read(folder) && ring.records.map(\.time) == [1010, 1015, 1020, 1025] && ring.fullReads == 1)
        // The first read itself can fall between the record and the header: the next one puts the record in its place.
        let late = Tail()
        folder.write(torn)
        #expect(late.read(folder) && late.records.map(\.time) == [1010, 1015, 1020])
        folder.write(folder.temps(6, capacity: 4))
        #expect(late.read(folder) && late.records.map(\.time) == [1010, 1015, 1020, 1025] && late.fullReads == 1)
    }

    @Test func `a record out of order among the new ones is left out as a whole read leaves it out`() {
        let folder = Folder()
        defer { folder.remove() }
        let ring = Tail()
        let times: [Double] = [1000, 1005, 1010, 900, 0, 1015, 1020, 1025, 1030, 1035]
        for count in [3, 5, 6, 8, 10] {
            let data = RingBuilder.temps(times.prefix(count).map { RingBuilder.temp($0) }, capacity: 6)
            folder.write(data)
            #expect(ring.read(folder))
            #expect(ring.records == RingFile.temps(data, magic: "FT5S"), "at \(count)")
        }
        #expect(ring.records.map(\.time) == [1015, 1020, 1025, 1030, 1035] && ring.fullReads == 1)
    }

    @Test func `the fans ring gives every fan to the temps record of the same time`() async {
        let folder = Folder()
        defer { folder.remove() }
        func fans(_ time: Double, _ rpm: [Float]) -> [UInt8] {
            RingBuilder.bytes(time) + (0..<10).flatMap { RingBuilder.bytes($0 < rpm.count ? rpm[$0] : 0) }
        }
        let temps = [1000.0, 1005, 1010].map { RingBuilder.temp($0, rpm: (2500, 2600)) }
        folder.write(RingBuilder.temps(temps, capacity: 8))
        // No fans ring, as on a Mac with two fans: the two of the temps record.
        #expect(RingFile.temps5s(in: folder.url).map(\.fans) == [[2500, 2600], [2500, 2600], [2500, 2600]])
        let reader = RingReader()
        #expect(await reader.short(in: folder.url).temps?.map(\.fans.count) == [2, 2, 2])
        // Three fans, written from the second record on; a value that is not a speed reads as 0.
        let records = [fans(1005, [2500, 2600, 2700]), fans(1010, [2510, 2610, .infinity])]
        folder.write(RingBuilder.file(magic: "FF5S", recordSize: 48, capacity: 8, records: records), "fans-5s.ring")
        let merged = RingFile.temps5s(in: folder.url)
        #expect(merged.map(\.fans.count) == [2, 10, 10])
        #expect(Array(merged[1].fans.prefix(4)) == [2500, 2600, 2700, 0] && merged[2].fans[2] == 0)
        #expect(await reader.short(in: folder.url).temps == merged)
        // Nothing new in either file: nothing to redraw.
        let unchanged = await reader.short(in: folder.url)
        #expect(unchanged.temps == nil && unchanged.events == nil)
    }

    @Test func `the History shows as many fans as the Mac has`() {
        let records = (0..<6).map { index -> TempRecord in
            TempRecord(
                time: Samples.now.timeIntervalSince1970 - Double(30 - index * 5), average: 70, low: 69, high: 71,
                fans: (0..<10).map { $0 < 4 ? 2000 + Double($0) * 100 : 0 }, targetRpm: 2500, level: 1, profile: 3, flags: 0)
        }
        let rings = RingData(temps5s: records, temps1m: records, events: [], procs: [])
        let four = HistorySeries.make(range: .tenMinutes, now: Samples.now, rings: rings, calendar: Samples.utc, fans: 4)
        #expect(four.fanCount == 4 && four.points.filter { !$0.isGap }.allSatisfy { $0.fans == [2000, 2100, 2200, 2300] })
        let two = HistorySeries.make(range: .tenMinutes, now: Samples.now, rings: rings, calendar: Samples.utc)
        #expect(two.fanCount == 2 && two.points.filter { !$0.isGap }.allSatisfy { $0.fans == [2000, 2100] })
        // The averaged ranges keep every fan too.
        let day = HistorySeries.make(range: .day, now: Samples.now, rings: rings, calendar: Samples.utc, fans: 4)
        #expect(day.points.filter { !$0.isGap }.allSatisfy { $0.fans == [2000, 2100, 2200, 2300] } && day.hasData)
    }
}
