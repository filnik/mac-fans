import Foundation
import Testing
@testable import FanMonitor

struct FancurveStatusTests {
    @Test func `parses the contract example`() throws {
        let status = try #require(Samples.status())
        #expect(status.state == .running)
        #expect(status.average == 84.1)
        #expect(status.reading == 93.9)
        #expect(status.sensor == "TVD0")
        #expect(status.level == 3)
        #expect(status.targetRpm == 4000)
        #expect(status.reason == .curve)
        #expect(status.downIn == nil)
        #expect(status.curve == .standard)
        #expect(status.fans == [.init(byApple: false, error: false), .init(byApple: false, error: false)])
    }

    @Test func `null average and reading parse while measuring`() throws {
        let status = try #require(Samples.status(["warming": true, "warm_readings": 3, "average": NSNull(), "reading": NSNull()]))
        #expect(status.warming)
        #expect(status.warmReadings == 3)
        #expect(status.average == nil)
        #expect(status.reading == nil)
    }

    @Test func `countdown fields parse`() throws {
        let status = try #require(Samples.status(["down_in": 130, "down_to_rpm": 3200]))
        #expect(status.downIn == 130)
        #expect(status.downToRpm == 3200)
    }

    @Test func `a missing or broken file means not running`() {
        #expect(FancurveStatus.current(from: nil, now: Samples.now) == nil)
        #expect(FancurveStatus.current(from: Data("{".utf8), now: Samples.now) == nil)
        #expect(FancurveStatus.current(from: Data("{}".utf8), now: Samples.now) == nil)
    }

    @Test func `stopped means not running and asleep does not`() {
        #expect(Samples.status(["state": "stopped"]) == nil)
        #expect(Samples.status(["state": "asleep"]) != nil)
    }

    @Test(arguments: [(15.0, true), (15.5, false), (3600.0, false)])
    func `a status older than 15 s means not running`(age: Double, running: Bool) {
        let data = Samples.json(["updated": Samples.now.timeIntervalSince1970 - age])
        #expect((FancurveStatus.current(from: data, now: Samples.now) != nil) == running)
    }

    @Test func `the path can be overridden for development`() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fancurve-\(UUID().uuidString).json")
        try Samples.json(["updated": Date.now.timeIntervalSince1970]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        setenv("FANCURVE_STATUS", file.path, 1)
        defer { unsetenv("FANCURVE_STATUS") }
        #expect(FancurveStatus.path == file.path)
        #expect(FancurveStatus.load(now: .now)?.sensor == "TVD0")
    }

    @Test(arguments: [(50.0, 0), (68.0, 1), (84.1, 3), (93.9, 4), (94.0, 5), (120.0, 5)])
    func `the curve maps a temperature to its level`(temperature: Double, level: Int) {
        #expect(Curve.standard.level(for: temperature) == level)
    }
}
