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
    /// The shorter wait when the temperature has dropped by two levels or more; nil with older daemons.
    var holdFar: Double?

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
    enum Reason: String, Decodable, Sendable {
        case curve, manual, apple, emergency, sensors, other
        init(from decoder: Decoder) throws {
            self = Reason(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }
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
    /// The hold the pending drop waits for: `hold`, or `hold_far` after a big drop. Absent in version 1.
    var downHold: Double?
    /// nil with the three Apple profiles (version 2).
    var curve: Curve?
    var fans: [Fan]
    /// What version 2 adds; nil with the daemon installed before profiles existed.
    var v2: StatusV2?

    static let staleAfter: TimeInterval = 15
    static let warmTarget = 5

    static var path: String {
        ProcessInfo.processInfo.environment["FANCURVE_STATUS"] ?? "/var/run/fancurve.json"
    }

    /// The status when fancurve is running; nil when the file is unreadable, says "stopped" or is stale, also when it
    /// is dated ahead of `now` (a clock set back would otherwise keep an old file fresh).
    static func current(from data: Data?, now: Date) -> FancurveStatus? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard var status = try? decoder.decode(FancurveStatus.self, from: data),
              status.state != .stopped, status.curve?.isValid ?? true,
              abs(now.timeIntervalSince1970 - status.updated) <= staleAfter else { return nil }
        status.v2 = (try? decoder.decode(StatusV2.self, from: data)).flatMap { $0.version >= 2 ? $0 : nil }
        return status
    }

    static func load(now: Date) -> FancurveStatus? {
        current(from: DaemonFile.read(path, limit: 64 << 10), now: now)
    }

    /// Every fan stays with Apple because Apple already spins it at least as fast as the curve.
    var appleIsHigher: Bool { !fans.isEmpty && fans.allSatisfy(\.byApple) }
    var isSafetyMaximum: Bool {
        reason == .emergency || reason == .sensors || curve.map { level > $0.topLevel } ?? false
    }
    /// False with the three Apple profiles, which leave the fans to macOS.
    var profileRunsFans: Bool { v2 == nil || curve != nil }
    /// Manual mode as it is running: during Power Nap the daemon suspends it and the profile runs instead.
    var manual: StatusV2.Manual? { v2.flatMap { $0.manual.active && !$0.isDark ? $0.manual : nil } }
    var manualSuspended: Bool { v2.map { $0.manual.active && $0.isDark } ?? false }
}

/// The fields PROTOCOL.md adds to the status file in version 2.
struct StatusV2: Decodable, Sendable, Equatable {
    enum PowerSource: String, Decodable, Sendable { case ac, battery }
    struct EnergyMode: Decodable, Sendable, Equatable {
        var error: String?
        /// The `powermode` read back for each source, -1 when unknown.
        var ac: Int?
        var battery: Int?
        private enum CodingKeys: String, CodingKey { case error, ac, battery }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            error = try? container?.decode(String.self, forKey: .error)
            ac = try? container?.decode(Int.self, forKey: .ac)
            battery = try? container?.decode(Int.self, forKey: .battery)
        }

        /// pmset failed and `source` is not in `powermode`.
        func refused(_ powermode: Int, on source: PowerSource) -> Bool {
            error != nil && (source == .ac ? ac : battery) != powermode
        }
    }
    struct Manual: Decodable, Sendable, Equatable {
        var active: Bool
        var percent: Int
        var until: Double?
    }
    struct KeepAwake: Decodable, Sendable, Equatable {
        var enabled: Bool
        var active: Bool
    }
    struct Event: Decodable, Sendable, Equatable {
        static let manualOffMaxCooling = "manual_off_max_cooling"
        var seq: Int
        var type: String
        var time: Double
    }

    var version: Int
    var powerSource: PowerSource
    var profile: Profile
    var profileAc: Profile
    var profileBattery: Profile
    var energyMode: EnergyMode?
    var manual: Manual
    var keepAwake: KeepAwake
    var event: Event?
    /// Power Nap (DarkWake): absent in older version 2 daemons.
    var dark: Bool?

    var isDark: Bool { dark == true }

    func profile(for source: PowerSource) -> Profile { source == .ac ? profileAc : profileBattery }
}

enum Format {
    private static let english = Locale(identifier: "en_US")

    /// A whole number for the text. Int(_:) stops the app on a value past Int's range or not finite, and the files
    /// fancurve writes are read as they are: an absurd value becomes the nearest bound, not a crash.
    static func whole(_ value: Double, in range: ClosedRange<Double> = -1e9...1e9) -> Int {
        value.isFinite ? Int(min(max(value, range.lowerBound), range.upperBound).rounded()) : 0
    }

    static func rpm(_ value: Double) -> String {
        whole(value).formatted(.number.locale(english))
    }

    static func temperature(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(english))
    }

    /// "2:10"
    static func clock(_ seconds: Double) -> String {
        let total = whole(seconds, in: 0...1e9)
        return "\(total / 60):" + (total % 60 < 10 ? "0" : "") + "\(total % 60)"
    }

    /// 180 → "3 min", 45 → "45 s"
    static func duration(_ seconds: Double) -> String {
        let total = whole(seconds)
        return total >= 60 && total % 60 == 0 ? "\(total / 60) min" : "\(total) s"
    }

    static func degrees(_ value: Double) -> String { "\(whole(value))" }

    /// "58:12", "1:00:00"
    static func countdown(_ seconds: Double) -> String {
        let total = whole(seconds, in: 0...1e9)
        guard total >= 3600 else { return clock(Double(total)) }
        return "\(total / 3600):" + String(format: "%02d:%02d", total % 3600 / 60, total % 60)
    }

    /// "14:20"
    static func time(_ date: Date, _ calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static func weekday(_ date: Date, _ calendar: Calendar = .current) -> String {
        ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][(calendar.component(.weekday, from: date) + 6) % 7]
    }

    /// "Tue 16:42"
    static func dayTime(_ date: Date, _ calendar: Calendar = .current) -> String {
        weekday(date, calendar) + " " + time(date, calendar)
    }

    /// "Tue 1 Dec"
    static func day(_ date: Date, _ calendar: Calendar = .current) -> String {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let parts = calendar.dateComponents([.day, .month], from: date)
        return "\(weekday(date, calendar)) \(parts.day ?? 1) \(months[((parts.month ?? 1) + 11) % 12])"
    }

    /// 95 → "1 h 35 min", 1500 → "1 d 1 h"
    static func span(minutes: Double) -> String {
        let total = max(1, Int(minutes.rounded()))
        let days = total / 1440, hours = total % 1440 / 60, rest = total % 60
        if days > 0 { return "\(days) d \(hours) h" }
        return hours > 0 ? (rest > 0 ? "\(hours) h \(rest) min" : "\(hours) h") : "\(rest) min"
    }

    /// 45 → "running for 45 s", 11_545 → "running for 3 h 12 min"
    static func runningFor(_ seconds: Double) -> String {
        let total = whole(seconds.rounded(.down), in: 0...1e9)
        return "running for " + (total < 60 ? "\(total) s" : span(minutes: Double(total / 60)))
    }

    static func watts(_ value: Double) -> String { temperature(value) + " W" }

    /// "—" below 0.05 Wh, "3.4 Wh", "42 Wh", "1.25 kWh"
    static func energy(_ wattHours: Double) -> String {
        if wattHours < 0.05 { return "—" }
        if wattHours < 10 { return temperature(wattHours) + " Wh" }
        if wattHours < 1000 { return "\(Int(wattHours.rounded())) Wh" }
        return (wattHours / 1000).formatted(.number.precision(.fractionLength(2)).locale(english)) + " kWh"
    }

    /// "—", "42 min", "3.5 h", "1.2 d"
    static func onTop(minutes: Int) -> String {
        if minutes <= 0 { return "—" }
        if minutes < 60 { return "\(minutes) min" }
        return minutes < 1440 ? temperature(Double(minutes) / 60) + " h" : temperature(Double(minutes) / 1440) + " d"
    }

    static func memory(bytes: Double) -> String {
        let megabytes = bytes / 1_048_576
        return megabytes >= 1024 ? temperature(megabytes / 1024) + " GB" : "\(Int(megabytes.rounded())) MB"
    }

    static func cpu(_ percent: Double) -> String {
        percent >= 100 ? "\(Int(percent.rounded()))%" : temperature(percent) + "%"
    }
}
