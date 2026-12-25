import Foundation

struct FanReading: Sendable, Equatable {
    var current: Double
    var target: Double
    var minimum: Double
    var maximum: Double
    var isManual: Bool

    /// An SMC value outside it (NaN included) reads as 0, like a failed read: the rows turn rpm into integers.
    static let realRange = 0.0...100_000

    var limits: FanLimits { FanLimits(minimum: minimum, maximum: maximum) }

    /// The speed to show beside the maximum. A fan at its maximum reads up to about 0.35 % over it, the tachometer's noise:
    /// less than 1 % over shows as the maximum, more is worth seeing. Only for showing: decisions and reports use `current`.
    var shownCurrent: Double {
        let over = current - maximum
        return Curve.plausibleMaximum.contains(maximum) && over > 0 && over * 100 < maximum ? maximum : current
    }
}

/// A fan's range, which fancurve's curve levels follow (`Curve.levelRpm`, `Curve.scaled(to:)`).
struct FanLimits: Sendable, Equatable {
    var minimum: Double
    var maximum: Double
}

struct SensorReading: Sendable, Equatable {
    var key: String
    /// nil when the read failed or the value is not a real temperature.
    var value: Double?

    static let realRange = 10.0...130.0
}

struct SMCSample: Sendable, Equatable {
    var fans: [FanReading] = []
    /// Hottest first, the unreadable ones last.
    var sensors: [SensorReading] = []

    var hottest: (key: String, value: Double)? {
        guard let first = sensors.first, let value = first.value else { return nil }
        return (first.key, value)
    }

    static func sorted(_ sensors: [SensorReading]) -> [SensorReading] {
        sensors.sorted { ($0.value ?? -.infinity) > ($1.value ?? -.infinity) }
    }
}

struct HistorySample: Sendable, Equatable {
    var time: Date
    var average: Double?
    var reading: Double?
    var fans: [Double]
    /// The curve level applied, nil while fancurve isn't running.
    var level: Int?
}

/// The app's own samples of the last ten minutes.
struct History: Sendable, Equatable {
    static let window: TimeInterval = 600
    private(set) var samples: [HistorySample] = []

    mutating func append(_ sample: HistorySample) {
        let cutoff = sample.time.addingTimeInterval(-Self.window)
        // Reopening the panel can sample faster than the timer. Keep the latest reading of each wall-clock second.
        let second = Date(timeIntervalSinceReferenceDate: sample.time.timeIntervalSinceReferenceDate.rounded(.down))
        samples.removeAll { $0.time < cutoff || $0.time >= second }
        samples.append(sample)
    }

    func nearest(to time: Date) -> HistorySample? {
        samples.min { abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time)) }
    }
}
