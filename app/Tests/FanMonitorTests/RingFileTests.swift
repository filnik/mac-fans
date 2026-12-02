import Foundation
import Testing
@testable import FanMonitor

struct RingFileTests {
    @Test func `reads the records of a ring that is not full yet`() {
        let data = RingBuilder.temps([
            RingBuilder.temp(1000, average: 70.5, low: 69, high: 72, rpm: (2500, 2510), target: 2500, level: 1, profile: .moderate),
            RingBuilder.temp(1005, average: 71, rpm: (0, 0), target: -1, level: 5, profile: .aggressive, flags: 0b11),
        ])
        let records = RingFile.temps(data, magic: "FT5S")
        #expect(records.count == 2)
        #expect(records[0] == TempRecord(
            time: 1000, average: 70.5, low: 69, high: 72, fans: [2500, 2510], targetRpm: 2500, level: 1, profile: 3, flags: 0))
        #expect(records[1].isManual && records[1].isMaxCooling)
        #expect(records[1].profile == Profile.aggressive.index)
        #expect(records[1].targetRpm == -1)
    }

    @Test func `a record without readings has no temperatures`() {
        let data = RingBuilder.temps([RingBuilder.temp(1000, average: 0, low: 0, high: 0, level: 6, flags: 8), RingBuilder.temp(1005, average: 71, low: 0, high: 0, flags: 8)])
        let records = RingFile.temps(data, magic: "FT5S")
        #expect(records[0].average == nil && records[0].low == nil && records[0].high == nil && records[0].level == 6)
        #expect(records[1].average == 71 && records[1].high == nil)
    }

    @Test func `a full ring starts from its oldest record`() {
        let data = RingBuilder.temps((0..<7).map { RingBuilder.temp(1000 + Double($0) * 5) }, capacity: 4)
        #expect(RingFile.temps(data, magic: "FT5S").map(\.time) == [1015, 1020, 1025, 1030])
    }

    @Test func `skips empty slots and records caught out of order`() {
        let data = RingBuilder.temps([
            RingBuilder.temp(1000), RingBuilder.temp(0), RingBuilder.temp(1010), RingBuilder.temp(900), RingBuilder.temp(1015),
            RingBuilder.temp(.nan),
        ])
        #expect(RingFile.temps(data, magic: "FT5S").map(\.time) == [1000, 1010, 1015])
    }

    @Test func `a full ring read between the record and the header keeps the older records`() {
        var data = RingBuilder.temps((0..<4).map { RingBuilder.temp(1000 + Double($0) * 5) }, capacity: 4)
        // The daemon has written the newest record over the oldest slot but not moved `next` yet.
        data.replaceSubrange(32..<40, with: RingBuilder.bytes(1020.0))
        #expect(RingFile.temps(data, magic: "FT5S").map(\.time) == [1005, 1010, 1015])
    }

    @Test func `one record a day ahead does not hide the ones after it`() {
        let data = RingBuilder.temps([
            RingBuilder.temp(1000), RingBuilder.temp(1005), RingBuilder.temp(1005 + 86_400), RingBuilder.temp(1010), RingBuilder.temp(1015),
        ])
        #expect(RingFile.temps(data, magic: "FT5S").map(\.time) == [1000, 1005, 1010, 1015])
    }

    @Test func `a broken file means no data`() {
        let good = RingBuilder.temps([RingBuilder.temp(1000), RingBuilder.temp(1005)], capacity: 8)
        #expect(RingFile.temps(good, magic: "FT5S").count == 2)
        #expect(RingFile.temps(nil, magic: "FT5S").isEmpty)
        #expect(RingFile.temps(Data(), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(good.prefix(20), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(good, magic: "FT1M").isEmpty)
        #expect(RingFile.temps(good.dropLast(1), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(Data(good.prefix(32)), magic: "FT5S").isEmpty)
        #expect(RingFile.events(good).isEmpty)

        func header(_ offset: Int, _ value: UInt32) -> Data {
            var data = good
            data.replaceSubrange(offset..<offset + 4, with: RingBuilder.bytes(value))
            return data
        }
        #expect(RingFile.temps(header(4, 2), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(header(8, 40), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(header(12, 0), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(header(12, 4_000_000_000), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(header(16, 8), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(header(20, 9), magic: "FT5S").isEmpty)
        #expect(RingFile.temps(Data((0..<500).map { _ in UInt8.random(in: 0...255) }), magic: "FT5S").isEmpty)
    }

    @Test func `reads events`() {
        let data = RingBuilder.file(magic: "FTEV", recordSize: 16, capacity: 4096, records: [
            RingBuilder.event(1000, seq: 1, .manualOn, arg: 60), RingBuilder.event(1100.5, seq: 2, .manualOffMaxCooling),
        ])
        #expect(RingFile.events(data) == [
            EventRecord(time: 1000, seq: 1, type: 1, arg: 60), EventRecord(time: 1100.5, seq: 2, type: 3, arg: 0),
        ])
        #expect(RingFile.events(data)[1].kind == .manualOffMaxCooling)
    }

    @Test func `reads the processes of a minute and leaves unused entries out`() {
        let data = RingBuilder.file(magic: "FTP1", recordSize: 400, capacity: 16, records: [
            RingBuilder.proc(1060, other: 2.5, [("java (Gradle daemon)", 9.5, 1), ("clang", 3, 42)]),
        ])
        let records = RingFile.procs(data)
        #expect(records.count == 1)
        #expect(records[0].otherWatts == 2.5)
        #expect(records[0].totalWatts == 15)
        #expect(records[0].entries == [
            ProcRecord.Entry(name: "java (Gradle daemon)", watts: 9.5, cpu: 50, memoryMB: 512, count: 1),
            ProcRecord.Entry(name: "clang", watts: 3, cpu: 50, memoryMB: 512, count: 42),
        ])
    }

    @Test func `the folder can be overridden and missing files read as empty`() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fancurve-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try RingBuilder.temps([RingBuilder.temp(1000)], capacity: 10_080, magic: "FT1M").write(to: folder.appendingPathComponent("temps-1m.ring"))
        try Data("not a ring".utf8).write(to: folder.appendingPathComponent("events.ring"))
        #expect(RingFile.temps1m(in: folder).count == 1)
        #expect(RingFile.temps5s(in: folder).isEmpty)
        #expect(RingFile.events(in: folder).isEmpty)
        #expect(RingFile.procs(in: folder).isEmpty)
        setenv("FANCURVE_DB", folder.path, 1)
        defer { unsetenv("FANCURVE_DB") }
        #expect(RingFile.directory.path == folder.path)
    }
}
