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

    @Test func `version 1 has none of the new fields`() throws {
        let status = try #require(Samples.status())
        #expect(status.v2 == nil)
        #expect(status.manual == nil)
        #expect(status.profileRunsFans)
    }

    @Test func `parses version 2`() throws {
        let until = Samples.now.timeIntervalSince1970 + 900
        let status = try #require(Samples.status(Samples.v2([
            "power_source": "battery", "profile": "aggressive", "profile_battery": "aggressive",
            "manual": ["active": true, "percent": 60, "until": until], "keep_awake": ["enabled": true, "active": false],
            "event": ["seq": 7, "type": "manual_on", "time": 1_764_679_000.5],
        ])))
        let v2 = try #require(status.v2)
        #expect(v2.powerSource == .battery)
        #expect(v2.profile == .aggressive && v2.profileAc == .moderate && v2.profileBattery == .aggressive)
        #expect(v2.manual == .init(active: true, percent: 60, until: until))
        #expect(status.manual?.percent == 60)
        #expect(v2.keepAwake == .init(enabled: true, active: false))
        #expect(v2.event == .init(seq: 7, type: "manual_on", time: 1_764_679_000.5))
        #expect(v2.energyMode?.error == nil)
        #expect(status.curve == .standard)
    }

    @Test func `a null curve means an Apple profile`() throws {
        let status = try #require(Samples.status(Samples.v2(["profile": "low-power", "profile_ac": "low-power", "curve": NSNull()])))
        #expect(status.curve == nil)
        #expect(status.v2?.profile == .lowPower)
        #expect(!status.profileRunsFans)
        #expect(!status.isSafetyMaximum)
    }

    @Test func `an energy mode error is kept`() throws {
        let status = try #require(Samples.status(Samples.v2(["energy_mode": ["ac": 2, "battery": 0, "error": "powermode refused"]])))
        #expect(status.v2?.energyMode?.error == "powermode refused")
    }

    @Test func `version 2 fields the app cannot read fall back to version 1`() throws {
        let status = try #require(Samples.status(Samples.v2(["profile": "turbo"])))
        #expect(status.v2 == nil)
        #expect(status.average == 84.1)
    }

    @Test func `a reason the app does not know still parses`() throws {
        let status = try #require(Samples.status(Samples.v2(["reason": "turbo"])))
        #expect(status.reason == .other)
        #expect(!status.isSafetyMaximum)
    }

    @Test(arguments: [("curve", false), ("manual", false), ("apple", false), ("sensors", true), ("emergency", true)])
    func `the five reasons of version 2 parse`(reason: String, maximum: Bool) throws {
        let status = try #require(Samples.status(Samples.v2(["reason": reason, "level": maximum ? 6 : 3])))
        #expect(status.reason.rawValue == reason)
        #expect(status.isSafetyMaximum == maximum)
    }

    @Test func `the hold of a pending drop parses and is absent in version 1`() throws {
        #expect(try #require(Samples.status(Samples.v2(["down_in": 40, "down_to_rpm": 0, "down_hold": 60]))).downHold == 60)
        #expect(try #require(Samples.status(["down_in": 130, "down_to_rpm": 3200])).downHold == nil)
    }

    @Test func `an absent power source reads as energy mode minus one and no event as seq 0`() throws {
        let status = try #require(Samples.status(Samples.v2([
            "energy_mode": ["ac": 0, "battery": -1, "error": "no powermode for battery"], "event": ["seq": 0, "type": "", "time": 0.0],
        ])))
        #expect(status.v2?.energyMode?.error == "no powermode for battery")
        #expect(status.v2?.event == .init(seq: 0, type: "", time: 0))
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
