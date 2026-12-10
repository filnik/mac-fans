import CSMC
import Foundation

/// Reads fans and chip sensors from the SMC. An actor because the SMC connection is one shared C global,
/// and because the key scan (~0.6 s) and a full sensor read (~50 ms) must stay off the main thread.
actor SMCReader {
    /// One reader for the whole app: the connection underneath is one C global.
    static let shared = SMCReader()

    private var isOpen = false
    private var sensorKeys: [UInt32] = []
    private var lastScan = Date.distantPast

    /// `sensors: false` skips the chip sensors and returns none.
    func sample(sensors: Bool) -> SMCSample {
        if !isOpen { isOpen = csmc_open() == 0 }
        guard isOpen else { return SMCSample() }
        return SMCSample(fans: fans(), sensors: sensors ? readSensors() : [])
    }

    /// Who holds the fans: for the check after the service is removed, and for the panel while no fancurve runs.
    func handback() -> FanHandback.Reading {
        if !isOpen { isOpen = csmc_open() == 0 }
        guard isOpen else { return FanHandback.Reading(modes: [], ftst: -1, readable: false) }
        // The raw mode: 3 is a fan macOS holds, which with Ftst at 1 is still driven (fancurve leaves it alone too)
        return FanHandback.reading(count: csmc_fan_count(), ftst: csmc_ftst()) { fan in
            let mode = csmc_fan_mode_raw(fan)
            return [0, 1, 3].contains(mode) ? mode : -1
        }
    }

    /// The shared reader's summary, for the report's sources.
    @Sendable static func reportSummary() async -> SMCSummary? { await shared.summary() }

    /// What the problem report says about the SMC: raw values, read only.
    func summary() -> SMCSummary {
        if !isOpen { isOpen = csmc_open() == 0 }
        guard isOpen else { return SMCSummary(open: false) }
        var key = [CChar](repeating: 0, count: 5)
        let count = csmc_fan_count()
        let fans = (0..<max(0, count)).map { fan in
            func value(_ what: String) -> Float? {
                var out: Float = 0
                return csmc_fan_value(fan, what, &out) == 0 ? out : nil
            }
            return SMCSummary.Fan(
                minimum: value("Mn"), maximum: value("Mx"), actual: value("Ac"), target: value("Tg"), mode: csmc_fan_mode_raw(fan))
        }
        let sensors = readSensors()
        return SMCSummary(
            modeKey: csmc_mode_key(&key) == 0 ? String(decoding: key.prefix(4).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil,
            ftst: csmc_ftst(), fanCount: count, fans: fans, sensors: sensors.count,
            answering: sensors.count { $0.value != nil }, hottest: sensors.first.flatMap { $0.value == nil ? nil : $0 })
    }

    private func fans() -> [FanReading] {
        (0..<max(0, csmc_fan_count())).map { fan in
            func value(_ what: String) -> Double {
                var out: Float = 0
                return csmc_fan_value(fan, what, &out) == 0 && FanReading.realRange.contains(Double(out)) ? Double(out) : 0
            }
            return FanReading(
                current: value("Ac"), target: value("Tg"), minimum: value("Mn"), maximum: value("Mx"),
                isManual: csmc_fan_mode(fan) == 1)
        }
    }

    private func readSensors() -> [SensorReading] {
        // The scan runs once; again, at most once a minute, only if it found nothing.
        if sensorKeys.isEmpty, Date.now.timeIntervalSince(lastScan) > 60 {
            lastScan = .now
            var keys = [UInt32](repeating: 0, count: 512)
            let found = csmc_scan_sensors(&keys, Int32(keys.count))
            sensorKeys = Array(keys.prefix(max(0, Int(found))))
        }
        return SMCSample.sorted(sensorKeys.map { key in
            var out: Float = 0
            let name = String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: key >> $0) }, as: UTF8.self)
            let value = csmc_read_sensor(key, &out) == 0 ? Double(out) : nil
            return SensorReading(key: name, value: value.flatMap { SensorReading.realRange.contains($0) ? $0 : nil })
        })
    }
}
