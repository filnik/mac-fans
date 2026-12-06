import Foundation

/// Fan profiles. History indices are stable across daemon versions.
enum Profile: String, CaseIterable, Decodable, Sendable {
    case apple, moderate, aggressive

    static let fancurveRun: [Profile] = [.moderate, .aggressive]

    init?(index: Int) {
        switch index {
        case 0...2: self = .apple  // retired indices 0 and 2 also used Apple's fans
        case 3: self = .moderate
        case 4: self = .aggressive
        default: return nil
        }
    }

    var index: Int {
        switch self {
        case .apple: 1
        case .moderate: 3
        case .aggressive: 4
        }
    }

    static func isRetiredEnergyProfile(_ id: String) -> Bool { id == "low-power" || id == "high-power" }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        if let profile = Self(rawValue: value) { self = profile }
        else if Self.isRetiredEnergyProfile(value) { self = .apple }  // old daemon status
        else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown profile")) }
    }

    var name: String {
        switch self {
        case .apple: "Apple"
        case .moderate: String(localized: "Moderate", comment: "Profile name")
        case .aggressive: String(localized: "Aggressive", comment: "Profile name")
        }
    }

    /// nil when Apple controls the fans.
    var curve: Curve? {
        switch self {
        case .moderate: .standard
        case .aggressive: Curve(
            thresholds: [62, 68, 74, 80, 86], rpm: [0, 2800, 3500, 4300, 5000, -1],
            hysteresis: 4, hold: 180, emergencyOn: 105, emergencyOff: 100)
        default: nil
        }
    }

    var averageSeconds: Int { self == .aggressive ? 15 : 30 }

    /// The line under the name in the profile menu.
    var line: String {
        switch self {
        case .apple: String(localized: "macOS runs the fans; Moderate in Power Nap.")
        case .moderate: String(localized: "Fans from 68 °C on a 30 s average.")
        case .aggressive: String(localized: "Fans from 62 °C on a 15 s average: sooner, louder.")
        }
    }

    /// The first sentence of `body`.
    var summary: String {
        switch self {
        case .apple: String(localized: "macOS runs the fans as it would without fancurve.")
        case .moderate, .aggressive: ""
        }
    }

    /// What Overview says in place of the curve.
    var body: String {
        switch self {
        case .apple:
            summary + " " + String(localized: "In Power Nap, where macOS keeps them quiet under load, fancurve uses Moderate.")
        case .moderate, .aggressive: ""
        }
    }
}

enum ManualDuration: Int, CaseIterable, Sendable {
    case fifteenMinutes = 900, hour = 3600, twoHours = 7200, untilSwitchBack = 0

    var label: String {
        switch self {
        case .fifteenMinutes: String(localized: "15 minutes")
        case .hour: String(localized: "1 hour")
        case .twoHours: String(localized: "2 hours")
        case .untilSwitchBack: String(localized: "Until I switch back")
        }
    }

    /// The shortest timed choice that covers what is left.
    static func covering(_ seconds: Double) -> ManualDuration {
        seconds <= 900 ? .fifteenMinutes : seconds <= 3600 ? .hour : .twoHours
    }
}

/// Manual mode sets one percentage for both fans, each over its own range.
enum ManualSpeed {
    static func rpm(percent: Int, minimum: Double, maximum: Double) -> Double {
        minimum + Double(min(max(percent, 0), 100)) / 100 * (maximum - minimum)
    }

    static func percent(rpm: Double, minimum: Double, maximum: Double) -> Int {
        guard maximum > minimum else { return 0 }
        return Int((min(max((rpm - minimum) / (maximum - minimum), 0), 1) * 100).rounded())
    }

    /// Where the fans are now, as one slider position.
    static func percent(of fans: [FanReading]) -> Int {
        guard !fans.isEmpty else { return 0 }
        let sum = fans.reduce(0) { $0 + percent(rpm: $1.current, minimum: $1.minimum, maximum: $1.maximum) }
        return Int((Double(sum) / Double(fans.count)).rounded())
    }

    /// The slider moves in steps of 5.
    static func snapped(_ fraction: Double) -> Int {
        Int((min(max(fraction, 0), 1) * 20).rounded()) * 5
    }
}

/// Whether the daemon can take commands.
enum DaemonLink: Sendable, Equatable {
    /// `needsUpdate`: a fancurve from before this app, still running after the app was replaced.
    case ready, needsUpdate, outdated, notRunning

    /// An older fancurve still takes the commands it knows.
    var takesCommands: Bool { self == .ready || self == .needsUpdate }
    /// The fancurve that is running does not know `quiet`.
    var isOld: Bool { self == .needsUpdate || self == .outdated }


    var reason: String? {
        switch self {
        case .ready, .needsUpdate: nil
        case .outdated: String(localized: "Needs a newer fancurve.")
        case .notRunning: String(localized: "Needs fancurve running.")
        }
    }
}
