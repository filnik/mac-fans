import Foundation
@testable import FanMonitor

enum Samples {
    static let now = Date(timeIntervalSince1970: 1_764_680_002)

    /// The contract's example, written 1.5 s before `now`, with fields replaced by `changes`.
    static func json(_ changes: [String: Any] = [:]) -> Data {
        var object: [String: Any] = [
            "version": 1, "pid": 4242, "updated": 1_764_680_000.5, "state": "running", "warming": false,
            "warm_readings": 5, "average": 84.1, "reading": 93.9, "sensor": "TVD0", "failed_readings": 0,
            "level": 3, "curve_level": 3, "target_rpm": 4000, "reason": "curve",
            "down_in": NSNull(), "down_to_rpm": NSNull(),
            "curve": [
                "thresholds": [68, 75, 82, 88, 94], "rpm": [0, 2500, 3200, 4000, 4800, -1],
                "hysteresis": 4, "hold": 180, "emergency_on": 105, "emergency_off": 100,
            ],
            "fans": [["by_apple": false, "error": false], ["by_apple": false, "error": false]],
        ]
        object.merge(changes) { $1 }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    static func status(_ changes: [String: Any] = [:]) -> FancurveStatus? {
        FancurveStatus.current(from: json(changes), now: now)
    }

    /// The version 2 fields of PROTOCOL.md on the power adapter with Moderate, replaced by `changes`.
    static func v2(_ changes: [String: Any] = [:]) -> [String: Any] {
        var object: [String: Any] = [
            "version": 2, "power_source": "ac", "profile": "moderate", "profile_ac": "moderate", "profile_battery": "apple",
            "energy_mode": ["ac": 0, "battery": 0, "error": NSNull()],
            "manual": ["active": false, "percent": 0, "until": NSNull()],
            "keep_awake": ["enabled": true, "active": true],
            "event": ["seq": 3, "type": "profile", "time": 1_764_670_000.0],
            "quiet": ["active": false, "until": NSNull()], "service": ["version": "0.1.0", "build": 1],
        ]
        object.merge(changes) { $1 }
        return object
    }

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }

    static let byApple = [["by_apple": true, "error": false], ["by_apple": true, "error": false]]

    static func smc(manual: Bool, rpm: Double = 4000, hottest: Double = 85) -> SMCSample {
        SMCSample(
            fans: [5349, 5777].map { FanReading(current: rpm, target: rpm, minimum: 1350, maximum: $0, isManual: manual) },
            sensors: [SensorReading(key: "TVD0", value: hottest), SensorReading(key: "TCMb", value: hottest - 1)])
    }
}
