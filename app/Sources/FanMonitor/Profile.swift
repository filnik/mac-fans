import Foundation

/// The five profiles of PROTOCOL.md, in the order of its table (the index the ring files store).
enum Profile: String, CaseIterable, Decodable, Sendable {
    case lowPower = "low-power", apple, highPower = "high-power", moderate, aggressive

    static let appleRun: [Profile] = [.lowPower, .apple, .highPower]
    static let fancurveRun: [Profile] = [.moderate, .aggressive]

    init?(index: Int) {
        guard Self.allCases.indices.contains(index) else { return nil }
        self = Self.allCases[index]
    }

    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    var name: String {
        switch self {
        case .lowPower: "Low Power"
        case .apple: "Apple"
        case .highPower: "High Power"
        case .moderate: "Moderate"
        case .aggressive: "Aggressive"
        }
    }

    /// nil for the profiles that leave the fans to macOS.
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

    /// The `pmset powermode` the profile sets; nil when it leaves the energy mode as it was.
    var powermode: Int? { self == .lowPower ? 1 : self == .highPower ? 2 : nil }

    /// The line under the name in the profile menu.
    var line: String {
        switch self {
        case .lowPower: "Switches the Mac to Low Power Mode: slower, cooler, quieter."
        case .apple: "macOS runs the fans; Moderate in Power Nap."
        case .highPower: "Switches the Mac to High Power Mode: faster, louder, not cooler."
        case .moderate: "Fans from 68 °C on a 30 s average."
        case .aggressive: "Fans from 62 °C on a 15 s average: sooner, louder."
        }
    }

    /// What Overview says in place of the curve.
    var body: String {
        switch self {
        case .lowPower:
            "Switches the Mac to Low Power Mode: it runs slower, cooler and quieter. Apple runs the fans; fancurve uses Moderate in Power Nap."
        case .apple:
            "macOS runs the fans as it would without fancurve. In Power Nap, where macOS keeps them quiet under load, fancurve uses Moderate."
        case .highPower:
            "Switches the Mac to High Power Mode: faster and louder, not cooler. Measured on this Mac: about 102 °C even with the fans at maximum. Apple runs the fans; fancurve uses Moderate in Power Nap."
        case .moderate, .aggressive: ""
        }
    }
}

enum ManualDuration: Int, CaseIterable, Sendable {
    case fifteenMinutes = 900, hour = 3600, twoHours = 7200, untilSwitchBack = 0

    var label: String {
        switch self {
        case .fifteenMinutes: "15 minutes"
        case .hour: "1 hour"
        case .twoHours: "2 hours"
        case .untilSwitchBack: "Until I switch back"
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
    case ready, outdated, notRunning

    var reason: String? {
        switch self {
        case .ready: nil
        case .outdated: "Needs a newer fancurve."
        case .notRunning: "Needs fancurve running."
        }
    }
}
