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

    /// Who holds the fans, for the check after the service is removed.
    func handback() -> FanHandback.Reading {
        if !isOpen { isOpen = csmc_open() == 0 }
        guard isOpen else { return FanHandback.Reading(modes: [], ftst: -1, readable: false) }
        return FanHandback.Reading(modes: (0..<max(0, csmc_fan_count())).map { csmc_fan_mode($0) }, ftst: csmc_ftst())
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
