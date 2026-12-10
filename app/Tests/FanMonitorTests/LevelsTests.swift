import Foundation
import Testing
@testable import FanMonitor

/// (9 Dec 2026) The curve's levels on each fan's own limits (PROTOCOL.md, Profiles): fancurve sends fan 0's in `rpm` and
/// every fan's in `rpm_fans`; the app shows this Mac's real speeds, and runs its own curves through the same rule
/// (`Curve.levelRpm`, fancurve.c's level_rpm) where the status has none.
struct LevelsTests {
    /// Aggressive as fancurve sends it on the 16" M1 Pro of 9 Dec (fans 1499 to 4296 and 4744 rpm).
    private static var m1pro: [String: Any] { [
        "thresholds": [62, 68, 74, 80, 86], "rpm": [0, 2800, 3500, 3765, 4031, -1],
        "rpm_fans": [[0, 2800, 3500, 3765, 4031, -1], [0, 2800, 3500, 4300, 4522, -1]],
        "hysteresis": 4, "hold": 180, "hold_far": 60, "step": 20, "step_slow": 30, "hold_last": 90, "busy_cpu": 150,
        "emergency_on": 105, "emergency_off": 100,
    ] }

    private static func fans(_ maximums: [Double], minimum: Double = 1499, rpm: Double = 3200, manual: Bool = true) -> SMCSample {
        SMCSample(
            fans: maximums.map { FanReading(current: rpm, target: rpm, minimum: minimum, maximum: $0, isManual: manual) },
            sensors: [SensorReading(key: "TVD0", value: 77), SensorReading(key: "TCMb", value: 76)])
    }

    private static func panel(_ changes: [String: Any] = [:], smc: SMCSample = fans([4296, 4744])) -> PanelModel {
        var fields = Samples.v2([
            "profile": "aggressive", "profile_ac": "aggressive", "curve": m1pro, "average": 77.2, "level": 3, "curve_level": 3,
            "target_rpm": 3765, "energy_override": ["ac": NSNull(), "battery": NSNull()], "keep_awake_blocked": NSNull(),
        ])
        fields.merge(changes) { $1 }
        return PanelModel.make(status: Samples.status(fields), smc: smc, fallbackCurve: .standard, now: Samples.now)
    }

    @Test func `the app runs a level on a fan's limits as fancurve does`() {
        // fancurve.c's test_levels: the same numbers
        let aggressive = Profile.aggressive.curve ?? .standard, moderate = Curve.standard
        func levels(_ curve: Curve, _ minimum: Double, _ maximum: Double) -> [Double] {
            curve.rpm.indices.map { curve.levelRpm($0, minimum: minimum, maximum: maximum) }
        }
        // the 16" M1 Pro: the levels under each fan's maximum stay, the others and the maximum share the rest in equal steps
        #expect(levels(aggressive, 1499, 4296) == [0, 2800, 3500, 3765, 4031, -1])
        #expect(levels(aggressive, 1499, 4744) == [0, 2800, 3500, 4300, 4522, -1])
        #expect(levels(moderate, 1499, 4296) == [0, 2500, 3200, 4000, 4148, -1])
        #expect(levels(moderate, 1499, 4744) == [0, 2500, 3200, 4000, 4372, -1])
        // a fan with every level under its maximum, and the reference fan: the curve's rpm
        #expect(levels(aggressive, 1499, 5349) == aggressive.rpm && levels(moderate, 1300, 5777) == moderate.rpm)
        // a Mac mini (4900 rpm): Moderate's 4800 is under it and stays; Aggressive's 5000 is not
        #expect(levels(moderate, 1499, 4900) == [0, 2500, 3200, 4000, 4800, -1])
        #expect(levels(aggressive, 1499, 4900) == [0, 2800, 3500, 4300, 4600, -1])
        // a level exactly at the maximum is not under it
        #expect(levels(moderate, 1499, 4800) == [0, 2500, 3200, 4000, 4400, -1])
        // a faster fan: the same share of its maximum
        #expect(levels(aggressive, 2317, 7826) == [0, 3793, 4741, 5825, 6773, -1])
        // a fan with no level under its maximum: from its minimum to its maximum in equal steps (200.2 rpm), to the nearest rpm
        #expect(levels(aggressive, 1499, 2500) == [0, 1699, 1899, 2100, 2300, -1])
        // never below the minimum; limits that are not plausible keep the curve's rpm (unread fans read as 0 in the app)
        #expect(moderate.levelRpm(1, minimum: 2600, maximum: 4296) == 2600 && moderate.levelRpm(2, minimum: 2600, maximum: 4296) == 3200)
        for (minimum, maximum) in [(0.0, 0.0), (1499, 1499), (4296, 1499), (500, 900), (1499, 20_001), (0, 4296), (1499, .nan)] {
            #expect(levels(aggressive, minimum, maximum) == aggressive.rpm)
        }
        // never above the maximum
        #expect(levels(aggressive, 1, 20_000).dropFirst().dropLast().allSatisfy { $0 <= 20_000 })
    }

    @Test func `the app's own curve runs on this Mac's fans and a curve from fancurve stays as it says`() {
        let scaled = Curve.standard.scaled(to: [FanLimits(minimum: 1499, maximum: 4296), FanLimits(minimum: 1499, maximum: 4744)])
        #expect(scaled.rpm == [0, 2500, 3200, 4000, 4148, -1])
        #expect(scaled.rpmFans == [[0, 2500, 3200, 4000, 4148, -1], [0, 2500, 3200, 4000, 4372, -1]])
        #expect(scaled.speeds(2) == [3200, 3200] && scaled.speed(fan: 1, level: 4) == 4372 && scaled.speed(fan: 5, level: 4) == 4148)
        #expect(scaled.scaled(to: [FanLimits(minimum: 1499, maximum: 7826)]) == scaled)  // already each fan's
        #expect(Curve.standard.scaled(to: []) == Curve.standard)  // no fans read: the reference
        // a fan without plausible limits, which fancurve would not drive: no levels, and fan 0's are the next fan's
        let half = Curve.standard.scaled(to: [FanLimits(minimum: 0, maximum: 0), FanLimits(minimum: 1499, maximum: 4744)])
        #expect(half.rpmFans == [nil, [0, 2500, 3200, 4000, 4372, -1]] && half.rpm == Curve.standard.rpm)
        #expect(half.speeds(4) == [4372] && half.speed(fan: 0, level: 4) == nil && half.label(4) == "4,372")
    }

    @Test func `rpm_fans is read when it has every level and left out otherwise without losing the status`() throws {
        let status = try #require(Samples.status(Samples.v2(["curve": Self.m1pro])))
        #expect(status.curve?.rpmFans?.count == 2 && status.curve?.speeds(4) == [4031, 4522])
        let bads: [Any] = [[[0, 1, 2]], "fast", [[0, 2800, 3500, 3765, 4031, "x"] as [Any]], [[Int]]()]
        for bad in bads {
            var curve = Self.m1pro
            curve["rpm_fans"] = bad
            let read = try #require(Samples.status(Samples.v2(["curve": curve])))
            #expect(read.curve?.rpmFans == nil && read.curve?.rpm == [0, 2800, 3500, 3765, 4031, -1])
        }
        // null: a fan fancurve does not drive (no plausible limits); the others are read
        var undriven = Self.m1pro
        undriven["rpm_fans"] = [[0, 2800, 3500, 3765, 4031, -1], NSNull()] as [Any]
        let one = try #require(Samples.status(Samples.v2(["curve": undriven])))
        #expect(one.curve?.rpmFans == [[0, 2800, 3500, 3765, 4031, -1], nil] && one.curve?.speeds(3) == [3765])
        #expect(one.curve?.speed(fan: 1, level: 3) == nil && one.curve?.speed(fan: 0, level: 3) == 3765)
        // an older fancurve: no rpm_fans, the same rpm on every fan
        var old = Self.m1pro
        old["rpm_fans"] = nil
        old["rpm"] = [0, 2800, 3500, 4300, 5000, -1]
        let older = try #require(Samples.status(Samples.v2(["curve": old])))
        #expect(older.curve?.rpmFans == nil && older.curve?.speeds(2) == [3500] && older.curve?.speed(fan: 1, level: 2) == 3500)
    }

    @Test func `the bar shows fan 0's speeds and every fan's under the pointer`() {
        let model = Self.panel()
        #expect(model.ladder.labels == ["Apple", "2,800", "3,500", "3,765", "4,031", "Max"])
        // the levels both fans reach have one speed: no help there
        #expect(model.ladder.help == ["", "", "", "Fan 1: 3,765 rpm\nFan 2: 4,300 rpm", "Fan 1: 4,031 rpm\nFan 2: 4,522 rpm", ""])
        #expect(model.card.title == "fancurve holds the fans at 3,765–4,300 rpm")
        // each fan's row says its own level speed; target_rpm is fan 0's
        #expect(model.fans.map(\.detail) == ["curve 3,765", "curve 4,300"])
        // fans at the same speed (a 16" M2 to M5): one number, and no help
        var same = Self.m1pro
        same["rpm"] = [0, 2800, 3500, 4300, 5000, -1]
        same["rpm_fans"] = [[0, 2800, 3500, 4300, 5000, -1], [0, 2800, 3500, 4300, 5000, -1]]
        let reference = Self.panel(["curve": same, "target_rpm": 4300], smc: Self.fans([5777, 5777]))
        #expect(reference.card.title == "fancurve holds the fans at 4,300 rpm" && reference.ladder.help.allSatisfy(\.isEmpty))
        #expect(reference.ladder.labels == ["Apple", "2,800", "3,500", "4,300", "5,000", "Max"])
        // a fan fancurve does not drive (null): only the other one's speeds, no help
        var half = Self.m1pro
        half["rpm_fans"] = [[0, 2800, 3500, 3765, 4031, -1], NSNull()] as [Any]
        let one = Self.panel(["curve": half])
        #expect(one.card.title == "fancurve holds the fans at 3,765 rpm" && one.ladder.help.allSatisfy(\.isEmpty))
    }

    @Test func `the way down matches down_to_rpm on fan 0's levels and names every fan's speeds`() {
        // the card of 9 Dec on the M1 Pro: at 64.3 °C from level 3, one level every 20 s, stopping at level 2, which
        // both fans reach (3,500 rpm)
        let model = Self.panel([
            "average": 64.3, "down_in": 15.5, "down_to_rpm": 3500, "down_hold": 20,
            "descent": ["reason": "process_done", "process": ["pid": 812, "name": "perl", "hint": "", "cpu": 3]],
        ])
        #expect(model.ladder.path == DescentPath(next: 2, stop: 2, below: 64))
        #expect(model.card.title == "Down to 3,500 rpm in 0:14")
        #expect(model.card.detail
            == "Slowing down: perl has finished. One level every 20 s down to 3,500 rpm, then 2,800 rpm once the average is below 64 °C.")
        let lowest = Self.panel(["average": 57.9, "down_in": 15.5, "down_to_rpm": 3500, "down_hold": 20])
        #expect(lowest.ladder.path == DescentPath(next: 2, stop: 0, below: nil))
        #expect(lowest.card.detail.hasSuffix("down to 2,800 rpm, then back to Apple after 90 s."))
        // from level 4 to level 3, where the fans differ: both speeds
        let high = Self.panel([
            "level": 4, "curve_level": 4, "target_rpm": 4031, "average": 75.2, "down_in": 15.5, "down_to_rpm": 3765, "down_hold": 20,
            "descent": ["reason": "process_done", "process": ["pid": 812, "name": "perl", "hint": "", "cpu": 3]],
        ])
        #expect(high.card.title == "Down to 3,765–4,300 rpm in 0:14")
    }

    @Test func `with no curve in the status the app says what fancurve would run on these fans`() {
        // the Apple profile: Moderate's level on each fan, at 89.1 °C its level 4 (4,148 and 4,372 rpm)
        let apple = Self.panel([
            "profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0, "curve_level": 0,
            "target_rpm": 0, "average": 89.1,
        ], smc: Self.fans([4296, 4744], rpm: 1600, manual: false))
        #expect(apple.card.detail == "This profile leaves them to macOS. Moderate would run them at 4,148–4,372 rpm.")
        // fancurve not running: the curve from before, on these fans the same way; a 14" with 7826 rpm runs every level louder
        let stopped = PanelModel.make(
            status: nil, smc: Self.fans([7826, 7826], minimum: 2317, rpm: 2400, manual: false), fallbackCurve: .standard, now: Samples.now,
            handback: FanHandback.Reading(modes: [0, 0], ftst: 0))
        #expect(stopped.card.detail == "Apple controls the fans. fancurve would run them at 4,335 rpm.")
        #expect(stopped.ladder.labels == ["Apple", "3,387", "4,335", "5,419", "6,502", "Max"])
    }

    @Test func `History labels a level with this Mac's speeds and an older record with its own`() {
        let scaled = (Profile.aggressive.curve ?? .standard).scaled(
            to: [FanLimits(minimum: 1499, maximum: 4296), FanLimits(minimum: 1499, maximum: 4744)])
        #expect(HistorySeries.curveLabel(scaled, 3) == "3,765–4,300 rpm")
        #expect(HistorySeries.curveLabel(scaled, 3, target: 3765) == "3,765–4,300 rpm")
        #expect(HistorySeries.curveLabel(scaled, 2, target: 3500) == "3,500 rpm")
        // written before each fan had its own levels: every fan had the record's 4,300
        #expect(HistorySeries.curveLabel(scaled, 3, target: 4300) == "4,300 rpm")
        #expect(HistorySeries.curveLabel(scaled, 0, target: 0) == "Apple" && HistorySeries.curveLabel(scaled, 5, target: -1) == "Max")
        #expect(HistorySeries.curveLabel(Profile.aggressive.curve ?? .standard, 2, target: 3500) == "3,500 rpm")
    }

    @Test func `History compares the record's target with fan 0's own level`() {
        // (10 Dec 2026) fan 0 not driven (limits that never read right): its target is the curve's rpm, 4,300 at
        // Aggressive's level 3, while the first driven fan (fan 1, 4,296 rpm) has 3,765. It used to be taken for a
        // record from before each fan had its levels
        let scaled = (Profile.aggressive.curve ?? .standard).scaled(
            to: [FanLimits(minimum: 1499, maximum: 65535), FanLimits(minimum: 1499, maximum: 4296)])
        #expect(scaled.speed(fan: 0, level: 3) == nil && scaled.speeds(3) == [3765])
        #expect(HistorySeries.curveLabel(scaled, 3, target: 4300) == "3,765 rpm")
        // and fan 1 at a level that is fan 0's, not the first driven fan's: a record of its own
        let both = (Profile.aggressive.curve ?? .standard).scaled(
            to: [FanLimits(minimum: 1499, maximum: 4744), FanLimits(minimum: 1499, maximum: 4296)])
        #expect(HistorySeries.curveLabel(both, 3, target: 4300) == "3,765–4,300 rpm")
        #expect(HistorySeries.curveLabel(both, 3, target: 3765) == "3,765 rpm")
    }

    @Test func `History takes each fan's levels from fancurve's status before the SMC's limits`() {
        let limits = [FanLimits(minimum: 1499, maximum: 4296), FanLimits(minimum: 1499, maximum: 65535)]
        // fancurve's status: fan 1 keeps 1499 to 4744, the last good limits, while the SMC reads 65535 now
        var live = (Profile.aggressive.curve ?? .standard).scaled(
            to: [FanLimits(minimum: 1499, maximum: 4296), FanLimits(minimum: 1499, maximum: 4744)])
        #expect(HistorySeries.levels(Profile.aggressive.curve ?? .standard, live: live, limits: limits).speeds(3) == [3765, 4300])
        // another profile: on the SMC's limits, where fan 1 has none now
        #expect(HistorySeries.levels(Profile.moderate.curve ?? .standard, live: live, limits: limits).speeds(4) == [4148])
        // a fan fancurve does not drive stays without levels, whatever the SMC reads now
        live.rpmFans?[1] = nil
        let good = [FanLimits(minimum: 1499, maximum: 4296), FanLimits(minimum: 1499, maximum: 4744)]
        #expect(HistorySeries.levels(Profile.moderate.curve ?? .standard, live: live, limits: good).speeds(4) == [4148])
        // no status curve, or an older fancurve without each fan's levels: the SMC's
        #expect(HistorySeries.levels(Profile.moderate.curve ?? .standard, live: nil, limits: good).speeds(4) == [4148, 4372])
        #expect(HistorySeries.levels(Profile.moderate.curve ?? .standard, live: .standard, limits: good).speeds(4) == [4148, 4372])
    }
}
