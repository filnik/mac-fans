import Foundation

/// The curve fancurve follows: `rpm[level]` applies while the average is below `thresholds[level]`.
struct Curve: Decodable, Sendable, Equatable {
    var thresholds: [Double]
    /// 0 = Apple's automatic, -1 = each fan's maximum.
    var rpm: [Double]
    var hysteresis: Double
    var hold: Double
    var emergencyOn: Double
    var emergencyOff: Double

    static let standard = Curve(
        thresholds: [68, 75, 82, 88, 94], rpm: [0, 2500, 3200, 4000, 4800, -1],
        hysteresis: 4, hold: 180, emergencyOn: 105, emergencyOff: 100)

    var isValid: Bool { !thresholds.isEmpty && rpm.count == thresholds.count + 1 }
    var topLevel: Int { rpm.count - 1 }

    func level(for temperature: Double) -> Int {
        thresholds.count { temperature >= $0 }
    }

    func clamped(_ level: Int) -> Int { min(max(level, 0), topLevel) }

    /// "Apple", "2,500", "Max".
    func label(_ level: Int) -> String {
        let value = rpm[clamped(level)]
        return value == 0 ? "Apple" : value < 0 ? "Max" : Format.rpm(value)
    }
}

/// What the fancurve daemon writes to /var/run/fancurve.json after every control cycle.
struct FancurveStatus: Decodable, Sendable, Equatable {
    enum State: String, Decodable, Sendable { case running, asleep, stopped }
    enum Reason: String, Decodable, Sendable { case curve, emergency, sensors }
    struct Fan: Decodable, Sendable, Equatable {
        var byApple: Bool
        var error: Bool
    }

    var updated: Double
    var state: State
    var warming: Bool
    var warmReadings: Int
    var average: Double?
    var reading: Double?
    var sensor: String?
    var failedReadings: Int
    /// What is applied: a curve level, or one past the top for the safety maximum.
    var level: Int
    var curveLevel: Int
    var targetRpm: Double
    var reason: Reason
    var downIn: Double?
    var downToRpm: Double?
    var curve: Curve
    var fans: [Fan]

    static let staleAfter: TimeInterval = 15
    static let warmTarget = 5

    static var path: String {
        ProcessInfo.processInfo.environment["FANCURVE_STATUS"] ?? "/var/run/fancurve.json"
    }

    /// The status when fancurve is running; nil when the file is unreadable, says "stopped" or is stale.
    static func current(from data: Data?, now: Date) -> FancurveStatus? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let status = try? decoder.decode(FancurveStatus.self, from: data),
              status.state != .stopped, status.curve.isValid,
              now.timeIntervalSince1970 - status.updated <= staleAfter else { return nil }
        return status
    }

    static func load(now: Date) -> FancurveStatus? {
        current(from: FileManager.default.contents(atPath: path), now: now)
    }

    /// Every fan stays with Apple because Apple already spins it at least as fast as the curve.
    var appleIsHigher: Bool { !fans.isEmpty && fans.allSatisfy(\.byApple) }
    var isSafetyMaximum: Bool { level > curve.topLevel || reason != .curve }
}

enum Format {
    private static let english = Locale(identifier: "en_US")

    static func rpm(_ value: Double) -> String {
        Int(value.rounded()).formatted(.number.locale(english))
    }

    static func temperature(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(english))
    }

    /// "2:10"
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):" + (total % 60 < 10 ? "0" : "") + "\(total % 60)"
    }

    /// 180 → "3 min", 45 → "45 s"
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 && total % 60 == 0 ? "\(total / 60) min" : "\(total) s"
    }

    static func degrees(_ value: Double) -> String { "\(Int(value.rounded()))" }
}
