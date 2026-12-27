import AppKit
import SwiftUI

/// preview.sh leaves out SMCReader.swift, which needs the C module: the renders never read the SMC.
actor SMCReader {
    static let shared = SMCReader()
    func handback() -> FanHandback.Reading { FanHandback.Reading(modes: [], ftst: -1, readable: false) }
}

// Renders every tab and state of the panel and the menu bar item to PNG, light and dark, from sample data.
@main
@MainActor
enum Preview {
    /// Wed 2 Dec 2026 14:20, as on the design's canvas.
    static let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 14, minute: 20)) ?? .now
    static var stamp: Double { now.timeIntervalSince1970 }

    static func status(_ changes: [String: Any] = [:], version: Int = 2) -> FancurveStatus? {
        var object: [String: Any] = [
            "version": version, "pid": 4242, "updated": stamp - 2, "state": "running", "warming": false,
            "warm_readings": 5, "average": 84.1, "reading": 85.0, "sensor": "TVD0", "failed_readings": 0,
            "level": 3, "curve_level": 3, "target_rpm": 4000, "reason": "curve", "down_in": NSNull(), "down_to_rpm": NSNull(),
            "curve": curve(.moderate),
            "fans": [["by_apple": false, "error": false], ["by_apple": false, "error": false]],
        ]
        if version >= 2 {
            object.merge([
                "power_source": "ac", "profile": "moderate", "profile_ac": "moderate", "profile_battery": "apple",
                "energy_override": ["ac": NSNull(), "battery": NSNull()], "descent": NSNull(), "keep_awake_blocked": NSNull(),
                "energy_mode": ["ac": 0, "battery": 0, "error": NSNull()], "manual": ["active": false, "percent": 0, "until": NSNull()],
                "keep_awake": ["enabled": true, "active": true], "event": ["seq": 3, "type": "profile", "time": stamp - 9000],
                "quiet": ["active": false, "until": NSNull()], "service": ["version": "0.1.0", "build": 1],
            ]) { $1 }
        }
        object.merge(changes) { $1 }
        return FancurveStatus.current(from: try! JSONSerialization.data(withJSONObject: object), now: now)
    }

    /// The profile's curve as fancurve sends it for these fans: fan 0's levels in `rpm`, every fan's in `rpm_fans` (9 Dec
    /// 2026, `Curve.levelRpm`). The sample Mac's two fans have the reference maximum, so the levels are the curve's own rpm.
    static func curve(_ profile: Profile, on fans: [FanLimits] = [FanLimits(minimum: 1350, maximum: 5777), FanLimits(minimum: 1350, maximum: 5777)]) -> [String: Any] {
        let curve = (profile.curve ?? .standard).scaled(to: fans)
        return ["thresholds": curve.thresholds, "rpm": curve.rpm, "rpm_fans": (curve.rpmFans ?? [curve.rpm]).map { $0.map { $0 as Any } ?? NSNull() }, "hysteresis": 4, "hold": 180,
                "hold_far": 60, "step": 20, "step_slow": 30, "hold_last": 90, "busy_cpu": 150, "emergency_on": 105, "emergency_off": 100]
    }

    static func smc(_ rpm: [Double], manual: Bool, top: Double, key: String = "TVD0") -> SMCSample {
        var seed: UInt64 = 20_261_202
        func random() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 33) / Double(1 << 31)
        }
        let groups = [("Tp0", 40), ("Tg0", 24), ("Tm0", 12), ("Tf0", 8), ("TPD", 16), ("TCM", 14), ("TVD", 10), ("TVV", 12)]
        let letters = Array("123456789ABCDEFGHIJKLMNOPQRSTUVWXYZacdefghijklmn")
        var sensors = [SensorReading(key: key, value: top), SensorReading(key: key == "TVD0" ? "TCMb" : "TVD0", value: top - 0.4)]
        for (prefix, count) in groups {
            for index in 0..<count { sensors.append(SensorReading(key: prefix + String(letters[index]), value: 35 + (top - 36) * (0.55 + 0.45 * random()))) }
        }
        return SMCSample(
            fans: rpm.enumerated().map {
                // the sample Mac, a 16" M5 Pro: both fans to 5,777 rpm, the curves' reference (it said 5,349 for the first)
                FanReading(current: $1, target: $1, minimum: 1350, maximum: 5777, isManual: manual)
            },
            sensors: SMCSample.sorted(sensors))
    }

    /// `handback`: who has the fans as the SMC reads them, for when no fancurve runs (`nil` changes).
    static func model(
        _ changes: [String: Any]?, _ smc: SMCSample, version: Int = 2, duration: ManualDuration = .untilSwitchBack, quiet: CallQuiet.Phase = .idle,
        handback: FanHandback.Reading = .init(modes: [0, 0], ftst: 0), awake: KeepAwake.Snapshot = KeepAwake.Snapshot(),
        charger: Charger.Snapshot? = nil
    ) -> PanelModel {
        let charger = charger ?? (awake.hasBattery ? pausedCharger : Charger.Snapshot())
        return PanelModel.make(
            status: changes.flatMap { status($0, version: version) }, smc: smc, fallbackCurve: .standard, now: now, lastDuration: duration,
            quiet: quiet, handback: handback, awake: awake, charger: charger)
    }

    // MARK: A week of samples, after the design's own generator

    static func noise(_ n: Int) -> Double {
        var x = (UInt32(truncatingIfNeeded: n) ^ 0x9E37_79B9) &* 0x85EB_CA6B
        x ^= x >> 13
        x = x &* 0xC2B2_AE35
        x ^= x >> 16
        return Double(x) / 4_294_967_296
    }

    /// Minutes since the start of the week shown: `week` is now, 860 = 14:20.
    static let week = 10_080
    static func at(_ day: Int, _ hour: Int, _ minute: Int) -> Int { day * 1440 + hour * 60 + minute - 860 }
    static func time(_ minute: Double) -> Double { stamp - (Double(week) - minute) * 60 }

    static let sleeps = [
        (at(0, 23, 55), at(1, 7, 40)), (at(1, 23, 30), at(2, 7, 55)), (at(2, 19, 30), at(3, 9, 30)), (at(3, 13, 10), at(3, 16, 0)),
        (at(3, 23, 40), at(4, 10, 15)), (at(4, 18, 0), at(5, 7, 50)), (at(5, 23, 20), at(6, 7, 45)), (at(6, 23, 50), at(7, 7, 45)),
    ]
    static let hot = [at(1, 15, 10), at(6, 16, 42)]
    static let byHand = [(at(2, 11, 0), at(2, 12, 30), 40), (at(7, 10, 5), at(7, 11, 5), 60)]
    static let changes = [(at(5, 9, 20), Profile.aggressive), (at(6, 18, 10), Profile.moderate)]
    static func profile(_ minute: Int) -> Profile { minute >= changes[0].0 && minute < changes[1].0 ? .aggressive : .moderate }

    /// The last ten minutes every 5 s: the climb to 84 °C of the Overview sample.
    static let ten: (reading: [Double], average: [Double], level: [Int], fans: [[Double]]) = {
        var reading: [Double] = [], average: [Double] = [], level: [Int] = [], fans: [[Double]] = []
        for index in 0...120 {
            let t = Double(index) * 5
            let s = min(1, max(0, (t - 40) / 440)), ease = s * s * (3 - 2 * s)
            reading.append(69.4 + 15.6 * ease + 1.1 * sin(t / 23) + 0.7 * sin(t / 9.7 + 1.3) + 0.45 * sin(t / 4.1 + 0.5))
        }
        var mean = 70.2
        for index in 0...120 {
            if index > 0 { mean += (reading[index] - mean) / 6 }
            average.append(mean)
        }
        let shift = 84.1 - average[120]
        reading = reading.map { $0 + shift }
        average = average.map { $0 + shift }
        reading[120] = 85.0
        var held = max(1, Curve.standard.level(for: average[0])), one = 2498.0, two = 2502.0
        let target = [0.0, 2500, 3200, 4000, 4800, 5777]
        for index in 0...120 {
            held = max(held, Curve.standard.level(for: average[index]))
            level.append(held)
            one += (target[held] - one) * 0.7
            two += (target[held] - two) * 0.7
            fans.append([one + 7 * sin(Double(index) * 1.7), two - 6 + 6 * sin(Double(index) * 2.3 + 1)])
        }
        fans[120] = [4012, 3994]
        return (reading, average, level, fans)
    }()

    static let rings: RingData = {
        let shares: [String: [Double]] = [
            "gradle": [0.55, 0.2, 0, 0, 0.06, 0.05, 0.14], "xcode": [0, 0, 0.45, 0.15, 0.05, 0.06, 0.29],
            "mixed": [0.36, 0.14, 0.21, 0.07, 0.02, 0.035, 0.165], "browse": [0, 0, 0, 0, 0.5, 0.22, 0.28],
            "base": [0, 0, 0, 0, 0.3, 0.22, 0.48],
        ]
        let names = ["java (Gradle daemon)", "java (Kotlin daemon)", "clang", "Xcode", "Google Chrome", "WindowServer"]
        var temps: [TempRecord] = [], procs: [ProcRecord] = [], averages = [Double?](repeating: nil, count: week + 1)
        var fans = [[Double]?](repeating: nil, count: week + 1)
        var one: Double?, two: Double?
        for minute in 1...week {
            if sleeps.contains(where: { minute >= $0.0 && minute < $0.1 }) {
                (one, two) = (nil, nil)
                continue
            }
            let active = profile(minute), curve = active.curve ?? .standard
            var temp: Double, low: Double, high: Double, flags: UInt8 = 4, kind = "base", level: Int
            if minute >= week - 10 {
                let index = min(120, (minute - (week - 10)) * 12)
                let window = ten.reading[max(0, index - 11)...index]
                (temp, low, high, level, kind) = (ten.average[index], window.min() ?? 0, window.max() ?? 0, ten.level[index], "mixed")
                (one, two) = (ten.fans[index][0], ten.fans[index][1])
            } else {
                let clock = minute + 860, day = clock / 1440, tod = clock % 1440
                let work = day != 3 && day != 4 && tod >= 510 && tod < 1170
                let slot = minute / 23, r = noise(slot)
                var burst = 0.0
                if work, r > 0.42 { burst = 0.55 + 0.45 * noise(slot + 7777) } else if !work, r > 0.86 { burst = 0.3 + 0.2 * noise(slot + 999) }
                let position = Double(minute - slot * 23)
                let envelope = burst > 0 ? min(1, position / 4) * min(1, (23 - position) / 7) : 0
                let load = (work ? 0.26 : tod >= 1170 || tod < 120 ? 0.13 : 0.18) + burst * envelope * 0.72 + 0.03 * sin(Double(minute) / 7)
                    + 0.03 * (noise(minute + 31) - 0.5)
                temp = 42 + 50 * load
                if active == .aggressive, temp > 70 { temp -= (temp - 70) * 0.12 }
                if minute >= week - 40 { temp = 69.6 + 1.1 * sin(Double(minute) / 3.1) + 0.5 * (noise(minute + 3) - 0.5) }
                var maxCooling = false
                for peak in hot {
                    let d = Double(minute - peak)
                    if d >= -28, d < -7 { temp = max(temp, 86 + 8 * (d + 28) / 21 + 0.8 * sin(Double(minute) / 2.3)) }
                    if d >= -7, d <= 5 {
                        temp = max(temp, d <= 0 ? 95 + 9 * (d + 7) / 7 : 104 - 1.8 * d)
                        if d >= -1, d <= 4 { maxCooling = true }
                    }
                }
                low = temp - (0.6 + 3.5 * load * noise(minute + 5))
                high = min(106.8, max(temp + (0.8 + 6 * load * noise(minute + 9)), maxCooling ? temp + 2.3 : 0))
                let percent = byHand.first { minute >= $0.0 && minute < $0.1 }?.2
                level = curve.level(for: temp)
                var targets: (Double, Double)
                if maxCooling {
                    (targets, flags, level) = ((5777, 5777), flags | 2, 5)
                } else if let percent {
                    targets = (ManualSpeed.rpm(percent: percent, minimum: 1350, maximum: 5777), ManualSpeed.rpm(percent: percent, minimum: 1350, maximum: 5777))
                    flags |= 1
                } else if level == 0 {
                    let apple = temp < 64 ? 0 : 1350 + (temp - 64) * 40
                    targets = (apple, apple * 1.06)
                } else {
                    targets = level == 5 ? (5777, 5777) : (curve.rpm[level], curve.rpm[level])
                }
                one = one == nil || targets.0 == 0 ? targets.0 : (one ?? 0) + (targets.0 - (one ?? 0)) * 0.6
                two = two == nil || targets.1 == 0 ? targets.1 : (two ?? 0) + (targets.1 - (two ?? 0)) * 0.6
                if minute >= week - 40 {
                    kind = "gradle"
                } else if hot.contains(where: { minute - $0 >= -28 && minute - $0 <= 6 }) {
                    kind = "mixed"
                } else if burst > 0, work {
                    let q = noise(slot + 555)
                    kind = q < 0.55 ? "gradle" : q < 0.8 ? "xcode" : "mixed"
                } else if burst > 0 {
                    kind = "browse"
                }
                if temp < 68 { flags &= ~4 }
            }
            averages[minute] = temp
            fans[minute] = [one ?? 0, two ?? 0]
            temps.append(TempRecord(
                time: time(Double(minute)), average: temp, low: low, high: high, fans: [one ?? 0, two ?? 0],
                targetRpm: level > 0 ? curve.rpm[min(level, 5)] : 0, level: level, profile: active.index, flags: flags))
            let total = max(3, (temp - 45) * 0.68) * (0.94 + 0.12 * noise(minute + 777))
            let raw = (shares[kind] ?? []).enumerated().map { $1 * (0.8 + 0.4 * noise(minute * 7 + $0 + 13)) }
            let watts = raw.map { $0 / raw.reduce(0, +) * total }
            procs.append(ProcRecord(
                time: time(Double(minute)), otherWatts: watts[6], totalWatts: total,
                entries: names.indices.filter { watts[$0] > 0 }.map {
                    ProcRecord.Entry(name: names[$0], watts: watts[$0], cpu: 0, memoryMB: 0, count: $0 == 2 ? 8 + Int(watts[$0] * 9) : 1)
                }))
        }

        // The last hour every 5 s: the minutes interpolated, then the ten-minute climb.
        var short: [TempRecord] = []
        for step in 0...720 {
            let ago = (720 - step) * 5
            if ago <= 600 {
                let index = (600 - ago) / 5
                short.append(TempRecord(
                    time: stamp - Double(ago), average: ten.average[index], low: ten.reading[index], high: ten.reading[index],
                    fans: ten.fans[index], targetRpm: Curve.standard.rpm[ten.level[index]], level: ten.level[index],
                    profile: Profile.moderate.index, flags: 4))
                continue
            }
            let position = Double(week) - Double(ago) / 60, minute = Int(position), fraction = position - Double(minute)
            guard let a = averages[minute], let b = averages[minute + 1], let f = fans[minute], let g = fans[minute + 1] else { continue }
            let value = a + (b - a) * fraction, reading = value + 1.1 * sin(Double(step) * 0.63) + 1.6 * (noise(step + 4242) - 0.5)
            let byHand = byHand.contains { minute >= $0.0 && minute < $0.1 }
            short.append(TempRecord(
                time: stamp - Double(ago), average: value, low: reading, high: reading,
                fans: [f[0] + (g[0] - f[0]) * fraction, f[1] + (g[1] - f[1]) * fraction], targetRpm: 0,
                level: Curve.standard.level(for: value), profile: Profile.moderate.index, flags: byHand ? 1 : 0))
        }

        var events: [(Double, EventRecord.Kind, UInt16)] = []
        for sleep in sleeps { events += [(time(Double(sleep.0)), .sleep, 0), (time(Double(sleep.1)), .wake, 0)] }
        for peak in hot { events += [(time(Double(peak) - 1), .maxCoolingOn, 0), (time(Double(peak) + 5), .maxCoolingOff, 0)] }
        for manual in byHand { events += [(time(Double(manual.0)), .manualOn, UInt16(manual.2)), (time(Double(manual.1)), .manualOff, 0)] }
        for change in changes { events.append((time(Double(change.0)), .profile, UInt16(change.1.index))) }
        events.sort { $0.0 < $1.0 }
        return RingData(
            temps5s: short, temps1m: temps,
            events: events.enumerated().map { EventRecord(time: $1.0, seq: UInt32($0 + 1), type: $1.1.rawValue, arg: $1.2) }, procs: procs)
    }()

    static let processes: ProcessSnapshot = {
        let me = getuid()
        func entry(_ pid: Int32, _ name: String, _ hint: String, _ path: String, own: Bool, _ watts: Double, _ cpu: Double, _ megabytes: Double) -> ProcessEntry {
            ProcessEntry(pid: pid, uid: own ? me : 0, name: name, path: path, hint: hint, watts: watts, cpu: cpu, memory: megabytes * 1_048_576)
        }
        return ProcessSnapshot(updated: stamp - 1, interval: 5, totalWatts: 26.4, processes: [
            entry(812, "java", "Gradle daemon", "/Library/Java/JavaVirtualMachines/jdk/bin/java", own: true, 9.6, 612, 3994),
            entry(815, "java", "Kotlin daemon", "/Library/Java/JavaVirtualMachines/jdk/bin/java", own: true, 3.8, 241, 2253),
            entry(4411, "clang", "", "/usr/bin/clang", own: true, 2.9, 99.6, 410),
            entry(4412, "clang", "", "/usr/bin/clang", own: true, 2.7, 98.9, 388),
            entry(640, "Xcode", "", "/Applications/Xcode.app/Contents/MacOS/Xcode", own: true, 1.9, 61.3, 2662),
            entry(4420, "swift-frontend", "", "/usr/bin/swift-frontend", own: true, 1.6, 97.2, 520),
            entry(180, "WindowServer", "", "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", own: false, 0.9, 24.1, 410),
            entry(0, "kernel_task", "", "", own: false, 0.8, 31.0, 96),
            entry(702, "Android Studio", "", "/Applications/Android Studio.app/Contents/MacOS/studio", own: true, 0.7, 12.4, 4915),
            entry(733, "Google Chrome", "", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", own: true, 0.4, 6.1, 1331),
            entry(301, "mds_stores", "", "/System/Library/Frameworks/CoreServices.framework/mds_stores", own: false, 0.3, 9.8, 120),
            entry(760, "Slack", "", "/Applications/Slack.app/Contents/MacOS/Slack", own: true, 0.2, 3.2, 640),
        ])
    }()

    /// What the details pane would have read for some of the processes above.
    static let gradle = ProcessDetails(
        user: NSUserName(), started: now.addingTimeInterval(-11_545), parentPid: 1, parentName: "launchd",
        arguments: [
            "-XX:MaxMetaspaceSize=1g", "-XX:+HeapDumpOnOutOfMemoryError", "-Xmx4g", "-Dfile.encoding=UTF-8", "-Duser.country=US", "-cp",
            NSHomeDirectory() + "/.gradle/wrapper/dists/gradle-8.14-bin/38aieal9i53h9rfe7vjup95b9/gradle-8.14/lib/gradle-daemon-main-8.14.jar",
            "org.gradle.launcher.daemon.bootstrap.GradleDaemon", "8.14",
        ])
    static let xcode = ProcessDetails(
        user: NSUserName(), started: now.addingTimeInterval(-189_000), parentPid: 1, parentName: "launchd", arguments: [],
        app: ProcessDetails.App(name: "Xcode", version: "26.1", identifier: "com.apple.dt.Xcode"))
    /// An app that runs from Documents: its bundle is not opened, so a letter for the icon and no version.
    static let inDocuments = ProcessEntry(
        pid: 5204, uid: getuid(), name: "Scanner", path: NSHomeDirectory() + "/Documents/projects/scanner/dist/Scanner.app/Contents/MacOS/Scanner",
        hint: "", watts: 2.4, cpu: 38.2, memory: 312 * 1_048_576)
    static let inDocumentsDetails = ProcessDetails(
        user: NSUserName(), started: now.addingTimeInterval(-7_860), parentPid: 1, parentName: "launchd", arguments: [],
        app: ProcessDetails.App(name: "Scanner", identifier: "com.example.scanner"))
    static let windowServer = ProcessDetails(user: "_windowserver", started: now.addingTimeInterval(-266_400), parentPid: 1, parentName: "launchd")
    /// A process that has left the list since it was selected.
    static let renderer = ProcessEntry(
        pid: 5120, uid: getuid(), name: "Google Chrome Helper (Renderer)",
        path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/131.0.6778.86/Helpers/"
            + "Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
        hint: "", watts: 0.1, cpu: 2, memory: 1)
    static let rendererDetails = ProcessDetails(
        user: NSUserName(), started: now.addingTimeInterval(-2_460), parentPid: 733, parentName: "Google Chrome",
        arguments: [
            "--type=renderer", "--lang=en-US", "--num-raster-threads=4", "--enable-main-frame-before-activation", "--renderer-client-id=7",
            "--time-ticks-at-unix-epoch=-1764600000000000", "--launch-time-ticks=2460000000", "--field-trial-handle=1718379636,r,1",
        ],
        app: ProcessDetails.App(name: "Google Chrome", version: "131.0.6778.86", identifier: "com.google.Chrome"))

    static var history: History {
        var history = History()
        for index in 0...120 {
            history.append(HistorySample(
                time: now.addingTimeInterval(Double(index) * 5 - 600), average: ten.average[index], reading: ten.reading[index],
                fans: ten.fans[index], level: ten.level[index]))
        }
        return history
    }

    @MainActor
    struct Shot {
        var name: String
        var model: PanelModel
        var tab = PanelTab.overview
        var settings = false
        var settingsTab = SettingsTab.general
        var preset = PanelPreset()
        var sheet: QuitSheet?
        var donation = false
        var notice: String?
        var service = ServiceModel.hidden
        var data = PanelData(rings: Preview.rings, processes: Preview.processes)
        var report: ReportSheet?
        var crashOffer = false
        var runaway = GuardSettings()
        var language = LanguageSetting()
    }

    // BatteryTabPanel.dc.html: minutes from 08:00, with a 30 W charger followed by a 100 W one.
    static let pausedCharger = Charger.Snapshot(
        state: .chargingPaused(percent: 80),
        reading: Charger.Reading(pluggedIn: true, rated: 100, powerIn: 21, load: 21, battery: 0, notCharging: true, percent: 80))

    static func powerTime(_ minute: Int) -> Double { stamp + Double(minute - 380) * 60 }

    static func powerSample(_ minute: Int, partial: Bool = false) -> PowerHistoryRecord {
        let m = Double(minute)
        let load: Double
        let battery: Double
        let percent: Double
        let rated: Double?
        switch minute {
        case ..<90:
            load = 12 + 0.7 * sin(m / 6)
            battery = -load
            percent = (86 - 15 * m / 90).rounded()
            rated = nil
        case ..<150:
            load = 45 + 1.6 * sin((m - 120) / 5)
            battery = 30 - load
            percent = max(61, (71 - 11 * (m - 90) / 60).rounded())
            rated = 30
        case ..<175:
            load = 21 + 0.8 * sin((m - 150) / 4)
            battery = 63 * pow(1 - (m - 150) / 25, 1.3)
            percent = min(79, (60 + 20 * (1 - pow(1 - (m - 150) / 25, 2.2))).rounded())
            rated = 100
        default:
            load = 20 + 1.6 * sin((m - 175) / 13) + 0.6 * sin((m - 175) / 3.3)
            battery = 0
            percent = 80
            rated = 100
        }
        return PowerHistoryRecord(time: powerTime(minute), powerIn: minute < 90 ? 0 : load + battery, load: load,
                                  battery: battery, rated: rated, percent: partial && (321..<335).contains(minute) ? nil : Int(percent),
                                  pluggedIn: minute >= 90)
    }

    static func batteryShot(
        _ name: String, sample: SMCSample, end: Int = 360, at: Int? = nil, range: HistoryRange = .sixHours,
        batteryFocus: Bool = false, card: Charger.State = .chargingPaused(percent: 80), load: PowerHistoryLoad? = nil,
        partial: Bool = false
    ) -> Shot {
        let point = powerSample(end)
        let charger: Charger.Snapshot = switch card {
        case .unavailable: Charger.Snapshot(state: .unavailable)
        case .chargingPaused: pausedCharger
        default: Charger.Snapshot(state: card, reading: Charger.Reading(
            pluggedIn: point.pluggedIn ?? false, rated: point.rated, powerIn: point.powerIn ?? 0, load: point.load ?? 0,
            battery: point.battery ?? 0, charging: (point.battery ?? 0) > 0, percent: point.percent), advice: card == .notEnough ? 60 : nil)
        }
        var shown = model([:], sample, charger: charger)
        shown.now = Date(timeIntervalSince1970: powerTime(end))
        var data = PanelData()
        data.rings.events = [EventRecord(time: powerTime(250), seq: 1, type: EventRecord.Kind.sleep.rawValue, arg: 0),
                             EventRecord(time: powerTime(265), seq: 2, type: EventRecord.Kind.wake.rawValue, arg: 0)]
        data.powerHistory = load ?? .ready((0...min(partial ? 350 : 360, end)).compactMap { minute in
            (251..<265).contains(minute) ? nil : powerSample(minute, partial: partial)
        })
        return Shot(name: "battery-tab-" + name, model: shown, tab: .battery,
                    preset: PanelPreset(batteryRange: range, batteryFocus: batteryFocus, batteryHover: at.map(powerTime)), data: data)
    }

    /// A charger that gives about nothing for 33 minutes while the battery goes from 94% (or `from`) down, then takes over
    /// again: minutes from 08:00, unplugged at 20 and plugged in at 40, as recorded on 26 December.
    static func heldSample(_ minute: Int, from: Int = 94) -> PowerHistoryRecord {
        let m = Double(minute), load = 32 + 9 * sin(m / 3) + 6 * sin(m / 1.3)
        let idle = (40..<73).contains(minute), pluggedIn = !(20..<40).contains(minute)
        let edge = minute == 40 ? 4.3 : minute == 73 ? 20 : nil
        let powerIn = edge ?? (idle ? 0.15 : pluggedIn ? load : 0)
        let percent = switch minute {
        case ..<20: from + 6
        case ..<40: from + 6 - (minute - 20) * 6 / 20
        case ..<73: from - (minute - 40) * 14 / 33
        default: from - 14
        }
        return PowerHistoryRecord(time: powerTime(minute), powerIn: powerIn, load: load, battery: powerIn - load,
                                  rated: pluggedIn ? 140 : nil, percent: percent, pluggedIn: pluggedIn)
    }

    static func heldShot(_ name: String, sample: SMCSample, end: Int, at: Int? = nil, from: Int = 94, batteryFocus: Bool = false) -> Shot {
        let point = heldSample(end, from: from)
        let reading = Charger.Reading(pluggedIn: true, rated: point.rated, powerIn: point.powerIn ?? 0, load: point.load ?? 0,
                                      battery: point.battery ?? 0, notCharging: true, percent: point.percent)
        let drain = end < 73 ? Charger.idleDrain(percent: point.percent) : nil
        var shown = model([:], sample, charger: Charger.Snapshot(state: Charger.state(.reading(reading), facts: Charger.Facts(drain: drain)), reading: reading))
        shown.now = Date(timeIntervalSince1970: powerTime(end))
        return Shot(name: name, model: shown, tab: .battery,
                    preset: PanelPreset(batteryRange: .hour, batteryFocus: batteryFocus, batteryHover: at.map(powerTime)),
                    data: PanelData(powerHistory: .ready((0...end).map { heldSample($0, from: from) })))
    }

    /// The report of the Overview sample, as the sheet shows it.
    static let reportInputs: DiagnosticInputs = {
        let log = (0..<40).map { index in
            let minute = 20 + index / 4, second = index % 4 * 15
            let average = 70.0 + Double(index) * 0.36, reading = average + 1.4
            let level = Curve.standard.level(for: average)
            return String(format: "02/12 13:%02ld:%02ld average %.1f °C, reading %.1f °C (TVD0) -> %@, rpm %ld/%ld%@", minute, second, average, reading,
                          level == 0 ? "automatic" : "\(Int(Curve.standard.rpm[level])) rpm", 2498 + index * 38, 2502 + index * 37,
                          index % 4 == 0 ? " (written)" : "")
        }
        return DiagnosticInputs(
            app: "Fan Monitor 0.1.0 (build 1)", macOS: "26.5.1 (25F80)", model: "Mac17,8", chip: "Apple M5 Pro", power: "power adapter",
            service: "by Fan Monitor (SMAppService), enabled", running: "yes, status written 2 s ago",
            status: #"{"version":2,"pid":4242,"updated":1796211598.0,"state":"running","warming":false,"warm_readings":5,"average":84.1,"reading":85.0,"sensor":"TVD0","failed_readings":0,"level":3,"curve_level":3,"target_rpm":4000,"reason":"curve","fans":[{"by_apple":false,"error":false},{"by_apple":false,"error":false}],"power_source":"ac","profile":"moderate"}"#,
            settings: "profile_ac=moderate\nprofile_battery=apple\nkeep_awake=1\nsaved_powermode_ac=-1\nsaved_powermode_battery=-1\n",
            smc: SMCSummary(
                modeKey: "F0md", ftst: -1, fanCount: 2,
                fans: [.init(minimum: 1350, maximum: 5777, actual: 4012, target: 4000, mode: 1),
                       .init(minimum: 1350, maximum: 5777, actual: 3994, target: 4000, mode: 1)],
                sensors: 138, answering: 138, hottest: SensorReading(key: "TVD0", value: 85.0)),
            log: ["02/12 11:02:14 start: 2 fans, 138 chip sensors",
                  "02/12 11:02:14 SMC: mode in F0md (now 0), without Ftst: direct manual; live sensors 138 of 138 (off 0, faulty 0)"] + log,
            crashes: [.none(process: "FanMonitor"), .none(process: "fancurve")])
    }()

    static func main() {
        // preview.sh adds -AppleLanguages (xx) for --locale: Foundation reads it, the renders don't.
        let arguments = CommandLine.arguments.enumerated().filter { index, argument in
            argument != "-AppleLanguages" && CommandLine.arguments[max(index - 1, 0)] != "-AppleLanguages"
        }.map(\.element)
        guard (2...3).contains(arguments.count) else { fatalError("preview OUTPUT-FOLDER [--live|--readme]") }
        let folder = URL(fileURLWithPath: arguments[1])
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        if arguments.last == "--live" { return live(folder) }
        if arguments.last == "--readme" { return readme(folder) }

        let byApple = [["by_apple": true, "error": false], ["by_apple": true, "error": false]]
        let none: [String: Any] = ["curve": NSNull(), "level": 0, "curve_level": 0, "target_rpm": 0, "fans": byApple]
        let asleep = ["enabled": true, "active": false]
        func with(_ a: [String: Any], _ b: [String: Any]) -> [String: Any] { a.merging(b) { $1 } }
        let working = model([:], smc([4012, 3994], manual: true, top: 85.0))
        let overview: [(String, PanelModel)] = [
            ("overview-working", working),
            ("overview-aggressive", model(
                ["profile": "aggressive", "profile_ac": "aggressive", "curve": curve(.aggressive), "average": 84.6, "reading": 85.3, "level": 4,
                 "curve_level": 4, "target_rpm": 5000, "updated": stamp - 1], smc([4993, 5006], manual: true, top: 85.3))),
            ("overview-apple", model(with(none, ["profile": "apple", "profile_ac": "apple"]), smc([1357, 1462], manual: false, top: 85.0))),
            ("overview-high-power", model(
                with(none, ["profile": "apple", "profile_ac": "apple", "average": 101.6, "reading": 103.4, "updated": stamp - 3,
                            "energy_mode": ["ac": 2, "battery": 0, "error": NSNull()]]),
                smc([5212, 5630], manual: false, top: 103.4))),
            ("overview-low-power", model(
                with(none, ["profile": "apple", "profile_ac": "apple", "average": 66.4, "reading": 67.9, "sensor": "TCMb", "keep_awake": asleep,
                            "energy_mode": ["ac": 1, "battery": 0, "error": NSNull()]]),
                smc([0, 0], manual: false, top: 67.9, key: "TCMb"))),
            ("overview-battery", model(
                with(none, ["power_source": "battery", "profile": "apple", "average": 63.2, "reading": 64.0, "sensor": "TCMb", "keep_awake": asleep,
                            "updated": stamp - 4]), smc([0, 0], manual: false, top: 64.0, key: "TCMb"))),
            ("overview-manual", model(
                ["average": 79.8, "reading": 80.6, "level": 2, "curve_level": 2, "updated": stamp - 1,
                 "manual": ["active": true, "percent": 60, "until": stamp + 3492]],
                smc([4006, 4006], manual: true, top: 80.6), duration: .hour)),
            ("overview-manual-until-switched-back", model(
                ["average": 81.2, "reading": 82.0, "level": 2, "curve_level": 2, "manual": ["active": true, "percent": 45, "until": NSNull()]],
                smc([3342, 3342], manual: true, top: 82.0))),
            ("overview-manual-ended", model(
                ["average": 103.9, "reading": 106.2, "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "emergency", "updated": stamp - 1,
                 "event": ["seq": 9, "type": "manual_off_max_cooling", "time": stamp - 20]], smc([5180, 5590], manual: true, top: 106.2))),
            ("overview-cool", model(
                ["average": 52.1, "reading": 52.4, "level": 0, "curve_level": 0, "target_rpm": 0, "keep_awake": asleep, "updated": stamp - 4],
                smc([0, 0], manual: false, top: 52.4))),
            ("overview-coming-down", model(
                ["average": 76.9, "reading": 74.2, "sensor": "TCMb", "down_in": 131, "down_to_rpm": 3200, "updated": stamp - 1],
                smc([4006, 3991], manual: true, top: 74.2, key: "TCMb"))),
            ("overview-apple-higher", model(
                ["average": 70.8, "reading": 72.5, "sensor": "TCMb", "level": 1, "curve_level": 1, "target_rpm": 2500, "fans": byApple,
                 "updated": stamp - 3], smc([2710, 2930], manual: false, top: 72.5, key: "TCMb"))),
            ("overview-max-cooling", model(
                ["average": 101.2, "reading": 105.8, "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "emergency", "updated": stamp - 3],
                smc([5104, 5512], manual: true, top: 105.8))),
            ("overview-sensors-failed", model(
                ["average": NSNull(), "reading": NSNull(), "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "sensors",
                 "failed_readings": 3, "keep_awake": asleep], SMCSample(fans: smc([5777, 5777], manual: true, top: 0).fans, sensors: []))),
            ("overview-measuring", model(
                ["warming": true, "warm_readings": 3, "average": NSNull(), "reading": 58.2, "sensor": "TCMb", "level": 0, "curve_level": 0,
                 "target_rpm": 0, "keep_awake": asleep], smc([1352, 1455], manual: false, top: 58.2, key: "TCMb"))),
            ("overview-not-running", model(nil, smc([1357, 1462], manual: false, top: 84.1))),
            ("overview-old-daemon", model([:], smc([4012, 3994], manual: true, top: 85.0), version: 1)),
            ("overview-power-nap-manual-suspended", model(
                ["dark": true, "profile": "apple", "profile_ac": "apple", "average": 83.4, "reading": 84.8, "level": 3, "curve_level": 3,
                 "target_rpm": 4000, "manual": ["active": true, "percent": 60, "until": stamp + 3000]],
                smc([4012, 3994], manual: true, top: 84.8), duration: .hour)),
            ("overview-no-fans", model(
                with(none, ["profile": "apple", "profile_ac": "apple", "fans": [], "average": 71.4, "reading": 72.6]),
                smc([], manual: false, top: 72.6))),
            ("overview-energy-error-not-applied", model(
                with(none, ["profile": "apple", "profile_ac": "apple",
                            "energy_mode": ["ac": 0, "battery": 0, "error": "powermode 2 not in effect on ac"]]),
                smc([1357, 1462], manual: false, top: 85.0))),
            ("overview-energy-error-missing", model(
                with(none, ["profile": "apple", "profile_ac": "apple",
                            "energy_mode": ["ac": -1, "battery": 0, "error": "no powermode for ac"]]),
                smc([1357, 1462], manual: false, top: 85.0))),
            ("overview-energy-error-pmset", model(
                with(none, ["profile": "apple", "profile_ac": "apple",
                            "energy_mode": ["ac": 0, "battery": 0, "error": "pmset timed out"]]),
                smc([1357, 1462], manual: false, top: 85.0))),
            ("overview-energy-error-unknown", model(
                with(none, ["profile": "apple", "profile_ac": "apple",
                            "energy_mode": ["ac": 0, "battery": 0, "error": "cannot save settings"]]),
                smc([1357, 1462], manual: false, top: 85.0))),
        ]
        var shots = overview.map { Shot(name: $0.0, model: $0.1) }
        shots.append(Shot(name: "settings", model: working, settings: true))
        shots.append(Shot(name: "settings-authorization-refused", model: working, settings: true,
                          notice: String(localized: "This build of Fan Monitor is not authorized to change settings.")))
        shots.append(Shot(name: "settings-command-timeout", model: working, settings: true,
                          notice: DaemonClient.notice(for: DaemonClient.Failure.refused("timeout"), emergencyOn: 105)))
        shots.append(Shot(name: "settings-not-running", model: overview[15].1, settings: true, settingsTab: .fans))
        shots.append(Shot(name: "energy-not-running", model: overview[15].1, tab: .energy))
        shots.append(Shot(name: "energy-error-not-applied", model: overview[19].1, tab: .energy))
        shots.append(Shot(name: "energy-error-missing", model: overview[20].1, tab: .energy))
        shots.append(Shot(name: "energy-error-pmset", model: overview[21].1, tab: .energy))
        shots.append(Shot(name: "energy-error-save", model: overview[22].1, tab: .energy))
        let services: [(String, PanelModel, ServiceModel)] = [
            ("not-installed", overview[15].1, .make(state: .notInstalled, running: false)),
            ("approval", overview[15].1, .make(state: .needsApproval, running: false)),
            ("running", working, .make(state: .enabled, running: true)),
            ("stopped", overview[15].1, .make(state: .enabled, running: false)),
            ("legacy", working, .make(state: .legacy, running: true)),
            ("removing", working, .make(state: .enabled, running: true, activity: .removing)),
            ("removing-handback", working, .make(state: .enabled, running: true, activity: .handingBack)),
            ("removed-power-history", overview[15].1, .make(state: .notInstalled, running: false, powerHistoryRemains: true)),
            ("problem", overview[15].1, .make(
                state: .notInstalled, running: false,
                problem: String(localized: "Move Fan Monitor to the Applications folder and open it from there: macOS starts the service from where the app is."))),
            ("removed-energy-unconfirmed", overview[15].1, .make(state: .notInstalled, running: false,
                problem: String(localized: "Removed. Check the energy mode in System Settings › Battery. fancurve could not confirm the final mode."))),
            // (review 11) Remove with the fans not back; an Update or Repair that failed with the fans not back; and one
            // whose new service waits for the approval: no restart asked for, no Report…, Login Items… and Remove
            ("removed-fans-not-back", overview[15].1, .make(state: .notInstalled, running: false,
                problem: FanHandback.problem(.init(modes: [1, 0], ftst: 1)))),
            ("update-failed", overview[15].1, .make(state: .notInstalled, running: false, problem: ServiceController.reinstallFailed(
                nil, held: .init(modes: [0, 3], ftst: 1), notRemoved: false, state: .notInstalled))),
            ("update-awaiting-approval", overview[15].1, .make(state: .needsApproval, running: false, problem: ServiceController.reinstallFailed(
                nil, held: .init(modes: [0, 3], ftst: 1), notRemoved: false, state: .needsApproval), report: false)),
        ]
        // A tall About tab: a long problem between the version and Updates, a failed Update or Repair with the fans set
        // manually and macOS's answer to register as SMAppService words it in that language. Not proven the tallest.
        let registerError = Locale.preferredLanguages.first?.hasPrefix("de") == true
            ? "Der Vorgang konnte nicht abgeschlossen werden. (SMAppServiceErrorDomain-Fehler 1.)"
            : "The operation couldn’t be completed. (SMAppServiceErrorDomain error 1.)"
        shots.append(Shot(
            name: "settings-service-tallest", model: working, settings: true, settingsTab: .about,
            service: .make(state: .enabled, running: true, problem: ServiceController.reinstallFailed(
                registerError, held: FanHandback.Reading(modes: [1, 3], ftst: 1), notRemoved: false, state: .notInstalled))))
        for (name, model, service) in services {
            shots.append(Shot(name: "settings-service-\(name)", model: model, settings: true, settingsTab: .about, service: service))
        }
        shots.append(Shot(name: "overview-service-not-installed", model: overview[15].1, service: services[0].2))
        shots.append(Shot(name: "overview-service-approval", model: overview[15].1, service: services[1].2))
        for (name, range) in [("10min", HistoryRange.tenMinutes), ("1h", .hour), ("6h", .sixHours), ("24h", .day), ("7d", .week)] {
            shots.append(Shot(name: "history-\(name)", model: working, tab: .history, preset: PanelPreset(historyRange: range)))
            shots.append(Shot(name: "processes-time-\(name)", model: working, tab: .processes, preset: PanelPreset(processMode: .time, processRange: range)))
        }
        shots.append(Shot(name: "history-10min-hover", model: working, tab: .history, preset: PanelPreset(historyHover: 0.62)))
        shots.append(Shot(name: "history-7d-hover", model: working, tab: .history, preset: PanelPreset(historyRange: .week, historyHover: 0.874)))
        shots.append(Shot(name: "history-7d-hover-asleep", model: working, tab: .history, preset: PanelPreset(historyRange: .week, historyHover: 0.66)))
        shots.append(Shot(name: "history-old-daemon-10min", model: overview[16].1, tab: .history, data: PanelData()))
        shots.append(Shot(name: "history-old-daemon-24h", model: overview[16].1, tab: .history, preset: PanelPreset(historyRange: .day), data: PanelData()))
        shots.append(Shot(name: "processes-now", model: working, tab: .processes))
        shots.append(Shot(name: "processes-now-by-memory", model: working, tab: .processes, preset: PanelPreset(processSort: .memory)))
        shots.append(Shot(name: "processes-now-kinds", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[0], details: gradle, hovered: 180)))
        shots.append(Shot(name: "processes-now-details", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[0], details: gradle)))
        shots.append(Shot(name: "processes-now-details-app", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[4], details: xcode)))
        var documents = PanelData(rings: rings, processes: processes)
        documents.processes?.processes.append(inDocuments)
        shots.append(Shot(
            name: "processes-now-details-app-in-documents", model: working, tab: .processes,
            preset: PanelPreset(selected: inDocuments, details: inDocumentsDetails), data: documents))
        shots.append(Shot(
            name: "processes-quit-confirm-app-in-documents", model: working, tab: .processes,
            preset: PanelPreset(selected: inDocuments, details: inDocumentsDetails),
            sheet: QuitSheet(kind: .confirm, process: inDocuments), data: documents))
        shots.append(Shot(
            name: "processes-now-details-system", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[6], details: windowServer)))
        shots.append(Shot(
            name: "processes-now-details-gone", model: working, tab: .processes, preset: PanelPreset(selected: renderer, details: rendererDetails)))
        shots.append(Shot(name: "processes-old-daemon", model: overview[16].1, tab: .processes, data: PanelData()))
        shots.append(Shot(
            name: "processes-quit-confirm", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[0], details: gradle),
            sheet: QuitSheet(kind: .confirm, process: processes.processes[0])))
        shots.append(Shot(
            name: "processes-quit-confirm-app", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[4], details: xcode),
            sheet: QuitSheet(kind: .confirm, process: processes.processes[4])))
        shots.append(Shot(
            name: "processes-force-quit", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[0], details: gradle),
            sheet: QuitSheet(kind: .force, process: processes.processes[0])))
        shots.append(Shot(
            name: "processes-quit-stuck", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[0], details: gradle),
            sheet: QuitSheet(kind: .stuck, process: processes.processes[0])))
        shots.append(Shot(
            name: "processes-time-24h-hover", model: working, tab: .processes,
            preset: PanelPreset(processMode: .time, processRange: .day, processHover: 0.09)))
        // Manual at 100 % until switched back, with the line about the Mac kept awake under the card.
        shots.append(Shot(name: "overview-manual-kept-awake", model: model(
            ["profile": "aggressive", "profile_ac": "aggressive", "curve": curve(.aggressive), "average": 81.2, "reading": 82.0, "level": 3,
             "curve_level": 3, "manual": ["active": true, "percent": 100, "until": NSNull()]], smc([5777, 5777], manual: true, top: 82.0))))
        shots.append(Shot(
            name: "overview-write-failed", model: model(
                ["average": 101.2, "reading": 105.8, "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "emergency", "updated": stamp - 3,
                 "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": false]]],
                smc([1350, 5512], manual: true, top: 105.8))))
        shots.append(Shot(name: "crash-offer", model: working, crashOffer: true))
        var afterCrash = reportInputs
        afterCrash.selectedCrash = CrashSummary(process: "fancurve", date: now, exception: "EXC_BAD_ACCESS (SIGSEGV)",
                                               termination: "Namespace SIGNAL, Code 11", frames: ["0   fancurve              main + 48"])
        afterCrash.crashes = []
        shots.append(Shot(name: "report-after-crash", model: working, report: ReportSheet(inputs: afterCrash)))
        shots.append(Shot(name: "report-reading", model: working, report: ReportSheet()))
        shots.append(Shot(name: "report", model: working, report: ReportSheet(inputs: reportInputs)))
        shots.append(Shot(
            name: "report-described-clipboard", model: working,
            preset: PanelPreset(reportDescription: "After waking from sleep the fans stayed at full speed for ten minutes, even with the chip at 45 °C."),
            report: ReportSheet(inputs: reportInputs, message: String(localized: "The full report is on the clipboard: paste it into the issue."), acted: true)))
        shots.append(Shot(name: "donation", model: working, donation: true))
        shots.append(Shot(
            name: "donation-processes", model: working, tab: .processes, preset: PanelPreset(selected: processes.processes[0], details: gradle),
            donation: true))
        let languages: [(String, LanguageSetting)] = [
            ("system", LanguageSetting()), ("restarting", LanguageSetting(choice: .italian, busy: true)),
            ("failed", LanguageSetting(choice: .german, failed: true)),
        ]
        let guards: [(String, GuardSettings)] = [
            ("off", GuardSettings()), ("on", GuardSettings(stopCommands: true, warnAll: true)),
            ("memguard", GuardSettings(warnAll: true, memguard: true)),
            ("any-command", GuardSettings(stopCommands: true, scope: .anyCommand)),
            ("any-command-memguard", GuardSettings(stopCommands: true, memguard: true, scope: .anyCommand)),

        ]
        for tab in SettingsTab.allCases {
            shots.append(Shot(name: "settings-tab-\(tab.rawValue)", model: working, settings: true, settingsTab: tab,
                              service: tab == .about ? .make(state: .enabled, running: true) : .hidden))
        }
        shots.append(Shot(name: "settings-runaway-panel", model: working, settings: true, settingsTab: .processes, runaway: guards[1].1))
        shots.append(Shot(name: "settings-language-failed-panel", model: working, settings: true, language: LanguageSetting(choice: .german, failed: true)))

        // Quiet during calls: the question over each kind of page, then the card while fancurve holds the quiet.
        var asking = overview[1].1
        asking.call = CallCard(app: "Google Chrome")
        asking.menu.badge = true
        let quietStatus: [String: Any] = [
            "profile": "aggressive", "profile_ac": "aggressive", "curve": curve(.aggressive), "average": 78.2, "reading": 79.0,
            "level": 0, "curve_level": 3, "target_rpm": 0, "reason": "quiet", "quiet": ["active": true, "until": stamp + 140],
            "updated": stamp - 2,
        ]
        let quiet = model(quietStatus, smc([1420, 1533], manual: false, top: 79.0))
        var unnamed = working
        unnamed.call = CallCard(app: nil)
        shots.append(Shot(name: "call-ask", model: asking))
        shots.append(Shot(name: "call-ask-no-name-settings", model: unnamed, settings: true))
        shots.append(Shot(name: "call-ask-processes", model: asking, tab: .processes))
        shots.append(Shot(name: "call-quiet", model: quiet))
        shots.append(Shot(name: "call-quiet-manual-suspended", model: model(
            with(quietStatus, ["manual": ["active": true, "percent": 60, "until": NSNull()]]), smc([1420, 1533], manual: false, top: 79.0))))
        // The call seems over: the question at the end, still quiet. Then Stay Quiet, or Quiet Fans on with no call.
        var ending = model(quietStatus, smc([1420, 1533], manual: false, top: 79.0), quiet: .confirming)
        ending.call = CallCard(app: "Google Chrome", endsIn: 7)
        ending.menu.badge = true
        shots.append(Shot(name: "call-end", model: ending))
        shots.append(Shot(name: "call-quiet-held", model: model(quietStatus, smc([1420, 1533], manual: false, top: 79.0), quiet: .held)))
        shots.append(Shot(name: "call-quiet-held-manual-suspended", model: model(
            with(quietStatus, ["manual": ["active": true, "percent": 60, "until": NSNull()]]), smc([1420, 1533], manual: false, top: 79.0),
            quiet: .held)))
        var always = working
        always.settings.calls = .always
        shots.append(Shot(name: "call-settings-always", model: always, settings: true))

        // A Mac with ten fans: the rows scroll and the rest of Overview stays in place, also with By hand at its tallest.
        let tenFans = [[String: Any]](repeating: ["by_apple": false, "error": false], count: 10)
        let tenRpm = [4012.0, 3994, 4020, 3987, 4003, 4031, 3979, 4008, 3990, 4015]
        shots.append(Shot(name: "overview-ten-fans", model: model(["fans": tenFans], smc(tenRpm, manual: true, top: 85.0))))
        shots.append(Shot(name: "overview-ten-fans-manual", model: model(
            ["fans": tenFans, "average": 79.8, "reading": 80.6, "level": 2, "curve_level": 2, "updated": stamp - 1,
             "manual": ["active": true, "percent": 60, "until": stamp + 3492]], smc(tenRpm, manual: true, top: 80.6), duration: .hour)))
        // A fancurve from before the app was replaced: no `quiet`, no `service`.
        let old = model(["quiet": NSNull(), "service": NSNull(), "energy_override": NSNull()], smc([4012, 3994], manual: true, top: 85.0))
        shots.append(Shot(name: "overview-needs-update", model: old, service: .make(state: .enabled, running: true, outdated: true)))
        shots.append(Shot(name: "settings-needs-update", model: old, settings: true, settingsTab: .about, service: .make(state: .enabled, running: true, outdated: true)))
        shots.append(Shot(name: "settings-needs-update-legacy", model: old, settings: true, settingsTab: .about, service: .make(state: .legacy, running: true, outdated: true)))
        // The energy mode macOS reports is not the one asked for: changed outside fancurve, or pmset failed.
        let highPower: [String: Any] = ["energy_mode": ["ac": 2, "battery": 0, "error": NSNull()]]
        shots.append(Shot(name: "call-quiet-high-power", model: model(with(quietStatus, highPower), smc([1420, 1533], manual: false, top: 79.0))))
        shots.append(Shot(name: "call-quiet-pending", model: model(with(quietStatus, with(highPower, ["energy_mode_pending": ["ac": 0]])), smc([1420, 1533], manual: false, top: 79.0))))
        let sample = smc([4012, 3994], manual: true, top: 85)
        let descending: [(String, String, [String: Any])] = [
            ("busy", "process_busy", [:]), ("done", "process_done", [:]),
            ("pending-done", "process_done", ["average": 76.9, "down_in": 12, "down_to_rpm": 3200, "down_hold": 20]),
            ("pending-busy", "process_busy", ["average": 76.9, "down_in": 131, "down_to_rpm": 3200, "down_hold": 180]),
            ("pending-cool", "chip_cool", ["average": 60.5, "down_in": 22, "down_to_rpm": 3200, "down_hold": 30]),
            ("held-by-reading", "process_done", ["average": 76.9, "down_in": 0, "down_to_rpm": 3200, "down_hold": 20]),
            ("last-level", "no_process", ["average": 60, "level": 1, "curve_level": 1, "target_rpm": 2500,
                                          "down_in": 60, "down_to_rpm": 0, "down_hold": 90]),
        ]
        for (name, reason, changes) in descending {
            let process: [String: Any] = ["pid": 812, "name": "java", "hint": "Gradle daemon", "cpu": 612]
            let descent: [String: Any] = ["reason": reason, "process": reason == "no_process" ? NSNull() as Any : process]
            shots.append(Shot(name: "overview-descent-\(name)", model: model(with(changes, ["descent": descent]), sample)))
        }
        // (9 Dec 2026) Aggressive on its way down: 4,300 rpm with the average at 64.3 °C, in 2,800's band. One level every
        // 20 s, and at this average the fans stop at 3,500: 2,800 needs it under 68 − 4 °C. Then from 5,000 at 66.2 °C, two
        // levels to go: 4,300 next, 3,500 where it stops, above the lowest speed.
        let aggressive: [String: Any] = [
            "profile": "aggressive", "profile_ac": "aggressive", "curve": curve(.aggressive), "sensor": "TCMz", "updated": stamp - 1,
            "descent": ["reason": "process_done", "process": ["pid": 4711, "name": "perl", "hint": "", "cpu": 12]],
        ]
        shots.append(Shot(name: "overview-descent-stops-at-next", model: model(with(aggressive, [
            "average": 64.3, "reading": 61.7, "level": 3, "curve_level": 3, "target_rpm": 4300,
            "down_in": 15, "down_to_rpm": 3500, "down_hold": 20]), smc([4296, 4310], manual: true, top: 61.7, key: "TCMz"))))
        shots.append(Shot(name: "overview-descent-stops-above-lowest", model: model(with(aggressive, [
            "average": 66.2, "reading": 63.0, "level": 4, "curve_level": 4, "target_rpm": 5000,
            "down_in": 6, "down_to_rpm": 4300, "down_hold": 20]), smc([4993, 5006], manual: true, top: 63.0, key: "TCMz"))))
        // At 60.0 °C the way down stops at the lowest speed, 2,800, and the card adds the 90 s kept there before Apple.
        shots.append(Shot(name: "overview-descent-stops-at-lowest", model: model(with(aggressive, [
            "average": 60.0, "reading": 59.1, "level": 3, "curve_level": 3, "target_rpm": 4300,
            "down_in": 9, "down_to_rpm": 3500, "down_hold": 20]), smc([4296, 4310], manual: true, top: 59.1, key: "TCMz"))))
        // (9 Dec 2026) Quiet Fans just turned off: fancurve holds both fans in manual at 5,000 rpm, and the second one has read
        // 0 for 10 s (`not_turning`), so fancurve asks it for its maximum until it turns. Before, its row said "spinning up…"
        // for as long as it stood still.
        var still = smc([4993, 0], manual: true, top: 81.4)
        still.fans[1].target = 5777
        shots.append(Shot(name: "overview-fan-not-turning", model: model([
            "profile": "aggressive", "profile_ac": "aggressive", "curve": curve(.aggressive), "average": 80.6, "reading": 81.4,
            "level": 4, "curve_level": 4, "target_rpm": 5000, "updated": stamp - 1,
            "fans": [["by_apple": false, "error": false], ["by_apple": false, "error": false, "not_turning": true]]], still)))
        // (9 Dec 2026) The levels on each fan's limits. The 16" M1 Pro (fans 1,499 to 4,296 and 4,744 rpm) with Aggressive at
        // level 3, where the two fans differ (3,765 and 4,300 rpm): the bar has fan 0's speeds, the card both fans', each fan
        // row its own; then on its way down at 64.3 °C to level 2, which both reach (3,500). A 14" M4 Pro (7,826 rpm, from
        // 2,317) with Moderate: every level louder than the reference.
        func fans(_ limits: [FanLimits], _ rpm: [Double], top: Double, key: String = "TVD0") -> SMCSample {
            var sample = smc(rpm, manual: true, top: top, key: key)
            sample.fans = zip(limits, rpm).map { FanReading(current: $1, target: $1, minimum: $0.minimum, maximum: $0.maximum, isManual: true) }
            return sample
        }
        let m1pro = [FanLimits(minimum: 1499, maximum: 4296), FanLimits(minimum: 1499, maximum: 4744)]
        let m1proAggressive: [String: Any] = ["profile": "aggressive", "profile_ac": "aggressive", "curve": curve(.aggressive, on: m1pro)]
        shots.append(Shot(name: "levels-m1pro-holding", model: model(with(m1proAggressive, [
            "average": 77.4, "reading": 78.1, "level": 3, "curve_level": 3, "target_rpm": 3765, "updated": stamp - 1]),
            fans(m1pro, [3771, 4296], top: 78.1))))
        shots.append(Shot(name: "levels-m1pro-coming-down", model: model(with(m1proAggressive, [
            "average": 64.3, "reading": 61.7, "sensor": "TCMb", "level": 3, "curve_level": 3, "target_rpm": 3765, "updated": stamp - 1,
            "down_in": 15, "down_to_rpm": 3500, "down_hold": 20,
            "descent": ["reason": "process_done", "process": ["pid": 4711, "name": "perl", "hint": "", "cpu": 12]]]),
            fans(m1pro, [3760, 4307], top: 61.7, key: "TCMb"))))
        // (10 Dec 2026) History on the M1 Pro: Aggressive throughout, each record at its level on these fans, so the label under
        // the pointer at level 3, 90 s ago, gives both fans' speeds (3,765–4,300 rpm), as Overview's card does.
        let m1Levels = (Profile.aggressive.curve ?? .standard).scaled(to: m1pro)
        var m1Rings = Preview.rings
        m1Rings.temps5s = m1Rings.temps5s.map { record in
            var point = record
            let level = record.level > 0 ? min(max(record.peakLevel, 1), 4) : 0
            point.profile = 4
            point.level = level
            point.levelMax = 0
            point.targetRpm = m1Levels.speed(fan: 0, level: level) ?? 0
            point.fans = level > 0 ? [0, 1].map { (m1Levels.speed(fan: $0, level: level) ?? 0) + Double($0 * 6 - 3) } : record.fans
            return point
        }
        shots.append(Shot(name: "history-m1pro-10min-hover", model: model(with(m1proAggressive, [
            "average": 77.4, "reading": 78.1, "level": 3, "curve_level": 3, "target_rpm": 3765, "updated": stamp - 1]),
            fans(m1pro, [3771, 4296], top: 78.1)), tab: .history, preset: PanelPreset(historyHover: 0.85), data: PanelData(rings: m1Rings)))
        // (10 Dec 2026) A MacBook Pro with Ftst whose fan 2 reads a maximum of 65,535 rpm from the start: fancurve drives all the
        // fans there or none, so both stay with macOS, both in error, fan 2 says why (`no_limits`) and the status says who has
        // them (`fans_by`). It keeps Moderate's level 3 and 4,000 rpm: the card says the fans stay with Apple and why, the bar
        // shows level 3 dashed, and the Max column widens for the five digits.
        var wrong = smc([2410, 2480], manual: false, top: 85.0)
        wrong.fans[1].maximum = 65535
        let wrongLimits = [FanLimits(minimum: 1350, maximum: 5777), FanLimits(minimum: 1350, maximum: 65535)]
        shots.append(Shot(name: "overview-limits-wrong", model: model([
            "curve": curve(.moderate, on: wrongLimits), "average": 84.1, "reading": 85.0, "level": 3, "curve_level": 3,
            "target_rpm": 4000, "updated": stamp - 1, "fans_by": "limits",
            "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true, "no_limits": true]]], wrong)))
        // (10 Dec 2026) macOS does not give the fans up (PROTOCOL.md, When macOS does not yield): fancurve leaves them to it
        // for 10 minutes, every fan in error, while the status keeps saying what Moderate asks for; 8 of them are left.
        shots.append(Shot(name: "overview-macos-keeps-fans", model: model([
            "average": 84.1, "reading": 85.0, "level": 3, "curve_level": 3, "target_rpm": 4000, "updated": stamp - 1,
            "fans_by": "macos", "fans_by_until": stamp + 480,
            "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true]]], smc([2410, 2480], manual: false, top: 85.0))))
        // The same Mac at max cooling, and with manual mode on: the cards never say the fans are at full speed or at 60%.
        let wrongFans: [[String: Any]] = [["by_apple": false, "error": true], ["by_apple": false, "error": true, "no_limits": true]]
        var wrongHot = smc([3100, 3150], manual: false, top: 106.2)
        wrongHot.fans[1].maximum = 65535
        shots.append(Shot(name: "overview-limits-wrong-max-cooling", model: model([
            "curve": curve(.moderate, on: wrongLimits), "average": 101.2, "reading": 105.8, "level": 6, "curve_level": 5,
            "target_rpm": -1, "reason": "emergency", "updated": stamp - 1, "fans_by": "limits", "fans": wrongFans], wrongHot)))
        shots.append(Shot(name: "overview-limits-wrong-manual", model: model([
            "curve": curve(.moderate, on: wrongLimits), "average": 79.8, "reading": 80.6, "level": 2, "curve_level": 2,
            "target_rpm": 3749, "reason": "manual", "updated": stamp - 1, "manual": ["active": true, "percent": 60, "until": NSNull()],
            "fans_by": "limits", "fans": wrongFans], wrong)))
        // Without Ftst the same fan stays with Apple alone, and fancurve drives the other: no `fans_by`. Manual mode names
        // the one fan it drives, and the card the one with Apple.
        var single = wrong
        single.fans[0] = FanReading(current: 3755, target: 3749, minimum: 1350, maximum: 5777, isManual: true)
        shots.append(Shot(name: "overview-limits-wrong-no-ftst-manual", model: model([
            "curve": curve(.moderate, on: wrongLimits), "average": 79.8, "reading": 80.6, "level": 2, "curve_level": 2,
            "target_rpm": 3749, "reason": "manual", "updated": stamp - 1, "manual": ["active": true, "percent": 60, "until": NSNull()],
            "fans": [["by_apple": false, "error": false], ["by_apple": false, "error": true, "no_limits": true]]], single)))
        // (10 Dec 2026) Ftst that cannot be cleared (PROTOCOL.md, Fans on other Macs): every fan held in manual at its maximum
        // whatever Moderate asks (`max_held`); then fan 2 not held there, so nobody drives it (`nobody`); and at max cooling
        // with both fans refusing their maximum, where the app used to read "the fans stay with Apple".
        let stuck: [[String: Any]] = [["by_apple": false, "error": true], ["by_apple": false, "error": true]]
        shots.append(Shot(name: "overview-fans-held-max", model: model([
            "average": 84.1, "reading": 85.0, "level": 3, "curve_level": 3, "target_rpm": 4000, "updated": stamp - 1,
            "fans_by": "max_held", "fans": stuck], smc([5771, 5782], manual: true, top: 85.0))))
        var unheld = smc([5771, 1820], manual: true, top: 85.0)
        unheld.fans[1].isManual = false
        shots.append(Shot(name: "overview-no-one-driving", model: model([
            "average": 84.1, "reading": 85.0, "level": 3, "curve_level": 3, "target_rpm": 4000, "updated": stamp - 1, "fans_by": "nobody",
            "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true, "by_nobody": true]]], unheld)))
        shots.append(Shot(name: "overview-no-one-driving-max-cooling", model: model([
            "average": 103.9, "reading": 106.2, "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "emergency", "updated": stamp - 1,
            "fans_by": "nobody", "fans": [["by_apple": false, "error": true, "by_nobody": true], ["by_apple": false, "error": true, "by_nobody": true]]],
            smc([1910, 1985], manual: false, top: 106.2))))
        // (review 6) No fancurve running: who has the fans, as the SMC reads them (`FanHandback.owner`). Apple's is
        // overview-not-running; then set manually (Stats on an M4: fan 1 custom, Ftst 1), held (Ftst 1, macOS let go), a failed read,
        // and a Mac without fans (review 7). Never red: only a running fancurve knows whether a fan is driven (review 9).
        // (review 11) And macOS's for now: every fan in mode 3 with Ftst still 1.
        let owners: [(String, SMCSample, FanHandback.Reading)] = [
            ("manual", unheld, .init(modes: [1, 0], ftst: 1)), ("held", smc([1910, 1985], manual: false, top: 85.0), .init(modes: [0, 0], ftst: 1)),
            ("macos", smc([1910, 1985], manual: false, top: 85.0), .init(modes: [3, 3], ftst: 1)),
            ("unknown", smc([1357, 1462], manual: false, top: 84.1), .init(modes: [], ftst: -1, readable: false)),
            ("no-fans", smc([], manual: false, top: 90.0), .init(modes: [], ftst: -1))]
        for (name, sample, reading) in owners {
            shots.append(Shot(name: "overview-not-running-\(name)", model: model(nil, sample, handback: reading)))
        }
        let m4pro = [FanLimits(minimum: 2317, maximum: 7826), FanLimits(minimum: 2317, maximum: 7826)]
        shots.append(Shot(name: "levels-7826-holding", model: model([
            "curve": curve(.moderate, on: m4pro), "average": 84.1, "reading": 85.0, "level": 3, "curve_level": 3, "target_rpm": 5419],
            fans(m4pro, [5412, 5425], top: 85.0))))
        let blocked = model(["power_source": "battery", "profile_battery": "moderate", "keep_awake_blocked": "battery_low", "keep_awake": asleep], sample)
        shots.append(Shot(name: "overview-awake-blocked", model: blocked))
        shots.append(Shot(name: "energy-awake-blocked", model: blocked, tab: .energy))
        shots.append(Shot(name: "energy-hot-info", model: working, tab: .energy, preset: PanelPreset(energyInfo: true)))
        shots.append(Shot(name: "energy-hot-off", model: model(["keep_awake": ["enabled": false, "active": false]], sample), tab: .energy))
        // Keep awake, the app's own: the states of the Energy tab, the Overview line each one says, and the cup in the menu bar.
        let asleepAt = now.addingTimeInterval(3600)
        // pmset reports only AC. fancurve still sends its stored profile and an unknown energy mode for the absent source.
        let desktopPower: [String: Any] = [
            "profile_battery": "moderate", "energy_mode": ["ac": 0, "battery": -1, "error": NSNull()],
            "energy_high_power": ["ac": false, "battery": NSNull()],
        ]
        let awakeStates: [(String, KeepAwake.Snapshot, [String: Any])] = [
            ("on", KeepAwake.Snapshot(choice: .h1, state: .on, expires: asleepAt), [:]),
            ("until-off", KeepAwake.Snapshot(choice: .untilOff, state: .on), [:]),
            ("display", KeepAwake.Snapshot(choice: .h1, state: .on, expires: asleepAt, options: .init(display: true)), [:]),
            ("not-user", KeepAwake.Snapshot(choice: .untilOff, state: .on, options: .init(userOnScreen: false)), [:]),
            ("waiting", KeepAwake.Snapshot(choice: .untilOff, state: .waiting, options: .init(onlyLocked: true)), [:]),
            ("paused", KeepAwake.Snapshot(choice: .h1, state: .paused(.battery), expires: asleepAt),
             ["power_source": "battery", "profile_battery": "moderate"]),
            ("paused-30", KeepAwake.Snapshot(choice: .untilOff, state: .paused(.battery), options: .init(floor: 30)),
             ["power_source": "battery", "profile_battery": "moderate"]),
            ("desktop", KeepAwake.Snapshot(choice: .h1, state: .on, expires: asleepAt, hasBattery: false), desktopPower),
            ("desktop-display", KeepAwake.Snapshot(choice: .untilOff, state: .on, options: .init(display: true), hasBattery: false), desktopPower),
        ]
        shots.append(Shot(name: "energy-keep-awake-off", model: working, tab: .energy))
        for (name, snapshot, changes) in awakeStates {
            let shown = model(changes, sample, awake: snapshot)
            shots.append(Shot(name: "energy-keep-awake-\(name)", model: shown, tab: .energy))
            if ["on", "until-off", "waiting", "paused"].contains(name) { shots.append(Shot(name: "overview-keep-awake-\(name)", model: shown)) }
        }
        let lidOpen = ["closed": false, "causes_sleep": true, "sleep_disabled": false]
        let lidClosed = ["closed": true, "causes_sleep": true, "sleep_disabled": false]
        let lidSleepDisabled = ["closed": false, "causes_sleep": false, "sleep_disabled": true]
        func lidGuard(
            enabled: Bool = true, state: String = "idle", sleepDisabled: Bool = false, acted: [String: Any]? = nil
        ) -> [String: Any] {
            ["enabled": enabled, "state": state, "asking_since": NSNull(), "held": false,
             "sleep_disabled": sleepDisabled, "acted": acted as Any? ?? NSNull()]
        }
        let lidStates: [(String, [String: Bool], Bool, Bool, Bool, Int)] = [
            ("sleep", lidOpen, false, false, false, 0),
            ("waiting", lidOpen, true, false, false, 0),
            ("armed", lidOpen, true, true, false, 0),
            ("closed", lidClosed, true, true, true, 0),
            ("low-power", lidClosed, true, true, true, 1),
            ("sleep-requested", lidClosed, true, false, true, 2),
            ("shutdown", lidClosed, false, false, true, 3),
            ("refused", lidSleepDisabled, false, false, false, 0),
        ]
        for (name, lid, enabled, armed, regime, level) in lidStates {
            var state: [String: Any] = ["enabled": enabled, "armed": armed, "regime": regime, "level": level,
                                        "threshold": 90, "latched": level >= 2]
            if level > 0 { state["trip"] = ["reason": "battery", "time": now.timeIntervalSince1970 - 20] }
            if level == 2 { state["slept_at"] = now.timeIntervalSince1970 - 15 }
            let shown = model(["lid": lid, "lid_awake": state, "lid_guard": lidGuard(sleepDisabled: lid["sleep_disabled"] == true)], sample)
            shots.append(Shot(name: "lid-\(name)", model: shown, tab: .energy, preset: PanelPreset(lidDetails: true)))
            if level == 2 || name == "refused" { shots.append(Shot(name: "lid-overview-\(name)", model: shown)) }
            if name == "armed" { shots.append(Shot(name: "lid-energy-armed", model: shown, tab: .energy)) }
        }
        let noServiceLid = model(nil, sample)
        shots.append(Shot(name: "lid-needs-service", model: noServiceLid, tab: .energy, preset: PanelPreset(lidDetails: true)))
        let desktop = model(desktopPower, sample, awake: KeepAwake.Snapshot(hasBattery: false))
        shots.append(Shot(name: "lid-desktop", model: desktop, tab: .energy))
        for tab in [SettingsTab.general, .fans] {
            shots.append(Shot(name: "settings-desktop-panel-\(tab.rawValue)", model: desktop, settings: true, settingsTab: tab))
        }
        shots.append(Shot(name: "energy-hot-info-desktop", model: desktop, tab: .energy, preset: PanelPreset(energyInfo: true)))
        let noFans = SMCSample()
        let lidPreset = PanelPreset(lidDetails: true)
        let lidAwakeOff: [String: Any] = ["enabled": false, "regime": false, "armed": false, "level": 0,
                                         "latched": false, "threshold": 90]
        let guardModels: [(String, [String: Any]?)] = [
            ("on", lidGuard()), ("off", lidGuard(enabled: false)), ("needs-update", nil),
            ("notifications-off", lidGuard()),
            ("notifications-off-sleep-disabled", lidGuard(sleepDisabled: true)),
            ("sleep-disabled-on", lidGuard(sleepDisabled: true)),
            ("sleep-disabled-off", lidGuard(enabled: false, sleepDisabled: true)),
        ]
        for (name, guardStatus) in guardModels {
            let lid = guardStatus?["sleep_disabled"] as? Bool == true ? lidSleepDisabled : lidOpen
            var shown = model(["lid": lid, "lid_awake": lidAwakeOff, "lid_guard": guardStatus as Any? ?? NSNull()], sample)
            shown.lidGuardNotificationsOff = name.hasPrefix("notifications-off")
            shots.append(Shot(name: "lid-guard-\(name)", model: shown, tab: .energy, preset: lidPreset))
            if name == "sleep-disabled-on" { shots.append(Shot(name: "lid-energy-sleep-disabled", model: shown, tab: .energy)) }
        }
        shots.append(Shot(name: "lid-guard-needs-service", model: noServiceLid, tab: .energy, preset: lidPreset))
        shots.append(Shot(name: "lid-guard-desktop", model: desktop, tab: .energy))
        let eventTime = now.timeIntervalSince1970 - 120
        for (name, action, lowPower, woke) in [
            ("low-power", "low_power", true, false), ("requested-low-power", "low_power", false, false),
            ("sleep", "sleep", false, true),
            ("low-power-and-sleep", "sleep", true, true), ("sleep-requested", "sleep", true, false),
            ("sleep-requested-without-low-power", "sleep", false, false),
            ("shutdown", "shutdown", true, false),
        ] {
            let acted: [String: Any] = ["action": action, "reason": "battery", "low_power": lowPower,
                                        "time": eventTime, "woke_at": woke ? eventTime + 60 as Any : NSNull()]
            let pending = action == "low_power" && !lowPower
            let shown = model(["lid": pending ? lidClosed : lidOpen, "lid_awake": lidAwakeOff,
                               "lid_guard": lidGuard(state: pending ? "low_power" : "idle", acted: acted)], sample)
            shots.append(Shot(name: "lid-guard-acted-\(name)", model: shown, tab: .energy, preset: lidPreset))
            shots.append(Shot(name: "overview-lid-guard-\(name)", model: shown))
        }
        var lidAwakeCooling = lidAwakeOff
        lidAwakeCooling["regime"] = true
        lidAwakeCooling["enabled"] = true
        for (regime, status) in [
            ("guard", ["lid_guard": lidGuard(state: "low_power")]),
            ("ladder", ["lid_awake": lidAwakeCooling, "lid_guard": lidGuard()]),
        ] {
            for (name, reason, percent) in [("higher", "manual", 85), ("lower", "curve", 20)] {
                let shown = model(with(status, ["lid": lidClosed, "reason": reason,
                                               "manual": ["active": true, "percent": percent]]), sample)
                shots.append(Shot(name: "lid-manual-\(regime)-\(name)", model: shown))
            }
        }
        var air = model(["fans": [], "lid": lidOpen, "lid_guard": lidGuard()], noFans)
        air.fanless = true
        shots.append(Shot(name: "lid-fanless", model: air, tab: .energy, preset: PanelPreset(lidDetails: true)))
        shots.append(Shot(name: "lid-guard-fanless", model: air, tab: .energy, preset: lidPreset))
        shots.append(Shot(name: "lid-energy-fanless", model: air, tab: .energy))
        // The chosen Battery boards share the same history fixture as the design.
        let weak = batteryShot("weak", sample: sample, end: 136, at: 120, range: .hour, card: .notEnough)
        shots += [
            batteryShot("good", sample: sample, end: 155, at: 153, range: .hour, card: .good),
            weak,
            batteryShot("on-battery", sample: sample, end: 75, at: 60, range: .hour, card: .onBattery),
            batteryShot("paused-power", sample: sample, at: 120),
            batteryShot("paused-battery", sample: sample, at: 120, batteryFocus: true),
            batteryShot("asleep", sample: sample, at: 255),
            batteryShot("24h", sample: sample, range: .day),
            batteryShot("empty", sample: sample, load: .ready([])),
            batteryShot("loading", sample: sample, load: .loading),
            batteryShot("error", sample: sample, load: .failed),
            batteryShot("unavailable", sample: sample, at: 327, batteryFocus: true, card: .unavailable, partial: true),
            Shot(name: "energy-no-power", model: working, tab: .energy),
        ]
        // Keep previews of the remaining live verdicts, including those outside the history fixture.
        let full = Charger.Snapshot(state: .full, reading: Charger.Reading(pluggedIn: true, rated: 100, powerIn: 21, load: 21,
                                                                          fullyCharged: true, percent: 100))
        let limit = Charger.Snapshot(state: .atLimit, reading: Charger.Reading(pluggedIn: true, rated: 30, powerIn: 28, load: 26,
                                                                             battery: 2, charging: true, percent: 40))
        for (name, snapshot) in [("full", full), ("limit", limit)] {
            shots.append(Shot(name: "battery-live-" + name, model: model([:], sample, charger: snapshot), tab: .battery,
                              data: PanelData(powerHistory: .ready([]))))
        }
        let plugOn = weak.model.charger
        let noPower = heldShot("battery-no-power", sample: sample, end: 65, from: 70)
        shots += [
            heldShot("battery-macos-uses-battery", sample: sample, end: 65),
            heldShot("battery-macos-used-battery-power", sample: sample, end: 85, at: 60),
            heldShot("battery-macos-used-battery-charge", sample: sample, end: 85, at: 60, batteryFocus: true),
            noPower,
            Shot(name: "overview-charger-no-power", model: model([:], sample, charger: noPower.model.charger)),
        ]
        shots.append(Shot(name: "overview-charger-not-enough", model: model([:], sample, charger: plugOn)))
        shots.append(Shot(name: "overview-charger-not-enough-keep-awake", model: model([:], sample, awake: KeepAwake.Snapshot(choice: .untilOff, state: .on), charger: plugOn)))
        let tenModel = model(["fans": tenFans], smc(tenRpm, manual: true, top: 85))
        var tenRings = Preview.rings
        tenRings.temps5s = tenRings.temps5s.map { record in
            var point = record
            point.fans = (0..<10).map { record.fans[$0 % 2] + Double($0 * 65) }
            return point
        }
        for hover in [nil, 0.62] as [Double?] {
            shots.append(Shot(name: "history-ten-fans-10min" + (hover == nil ? "" : "-hover"), model: tenModel, tab: .history,
                              preset: PanelPreset(historyHover: hover), data: PanelData(rings: tenRings)))
        }
        let energyStates: [(String, [String: Any])] = [
            ("plain", [:]),
            ("pending", ["energy_mode_pending": ["ac": 2, "battery": NSNull()]]),
            ("call", with(quietStatus, ["energy_override": ["ac": ["by": "quiet", "after": 2], "battery": NSNull()]])),
            ("released", ["energy_override": ["ac": ["by": "quiet", "after": 1, "released": true], "battery": NSNull()]]),
            ("no-mode", ["energy_mode": ["ac": 0, "battery": -1, "error": NSNull()]]),
            // A Mac without High Power (16" M1 Pro): only lowpowermode. The menus offer Automatic and Low Power; before
            // 9 Dec 2026 both rows were "—" and grey there. Then a call's Low Power step on such a Mac.
            ("no-high-power", ["energy_high_power": ["ac": false, "battery": false],
                               "energy_mode": ["ac": 0, "battery": 1, "error": NSNull()]]),
            ("no-high-power-call", with(quietStatus, [
                "energy_high_power": ["ac": false, "battery": false], "energy_mode": ["ac": 1, "battery": 0, "error": NSNull()],
                "energy_override": ["ac": ["by": "quiet", "after": 0, "released": false, "mode": 1], "battery": NSNull()],
            ])),
        ]
        for (name, changes) in energyStates {
            shots.append(Shot(name: name == "plain" ? "energy-default" : "energy-\(name)", model: model(changes, sample), tab: .energy))
        }
        // (9 Dec 2026) High Power on a Mac without it: refused by fancurve (the footer: an older app, or a hand at the
        // socket), and a choice of it from before the first read settled as Automatic (the section's note)
        let noHigh: [String: Any] = ["energy_high_power": ["ac": false, "battery": false], "energy_mode": ["ac": 0, "battery": 0, "error": NSNull()]]
        shots.append(Shot(name: "energy-no-high-power-refused", model: model(noHigh, sample), tab: .energy,
                          notice: EnergyModeError.notice(for: DaemonClient.Failure.refused("no high power"))))
        shots.append(Shot(name: "energy-no-high-power-error", model: model(with(noHigh, [
            "energy_mode": ["ac": 0, "battery": 0, "error": "no high power on ac"]]), sample), tab: .energy))
        let serviceStates: [(String, ServiceModel)] = [
            ("update", .make(state: .enabled, running: true, outdated: true)),
            ("repair", .make(state: .enabled, running: false)),
            ("updating", .make(state: .enabled, running: true, outdated: true, activity: .updating)),
            ("repairing", .make(state: .enabled, running: false, activity: .repairing)),
            ("update-source", .make(state: .legacy, running: true, outdated: true)),
            ("update-unavailable", .make(state: .unavailable, running: true, outdated: true)),
        ]
        // The last ten minutes recorded in Power Nap, under the pointer.
        var nap = Preview.rings
        nap.temps5s = nap.temps5s.map { record in
            var record = record
            (record.flags, record.profile) = (record.flags | 16, Profile.apple.index)
            return record
        }
        shots.append(Shot(
            name: "history-10min-hover-power-nap", model: working, tab: .history, preset: PanelPreset(historyHover: 0.62),
            data: PanelData(rings: nap, processes: Preview.processes)))

        let loginStates: [(String, LoginItemStatus)] = [("on", .on), ("off", .off), ("approval", .needsApproval), ("unavailable", .unavailable), ("outside", .notInApplications)]
        let removalStates = services.filter { $0.0.hasPrefix("remov") }
        let sampleUpdates = UpdateSettings(available: true, canCheck: true, version: AppVersion(version: "0.1.0", build: 1))
        // PREVIEW_ONLY=name,name renders only the shots whose names start with one of them, and nothing else: a quick look,
        // in another language too (preview.sh --locale). Empty, or only commas, is as if unset: everything.
        let prefixes = (ProcessInfo.processInfo.environment["PREVIEW_ONLY"] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let only = prefixes.isEmpty ? nil : prefixes
        if let only {
            for prefix in only where !shots.contains(where: { $0.name.hasPrefix(prefix) }) {
                FileHandle.standardError.write(Data("PREVIEW_ONLY: no shot's name starts with \"\(prefix)\"\n".utf8))
            }
            shots = shots.filter { shot in only.contains { shot.name.hasPrefix($0) } }
        }
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            for shot in shots {
                var preset = shot.preset
                preset.settingsTab = shot.settingsTab
                let view = PanelView(
                    model: shot.model, history: history, data: shot.data, sheet: shot.sheet, donation: shot.donation, notice: shot.notice, service: shot.service,
                    report: shot.report, crashOffer: shot.crashOffer, runaway: shot.runaway, language: shot.language, updates: sampleUpdates,
                    preset: preset, tab: shot.tab, settings: shot.settings
                )
                .padding(20)
                .background(scheme == .dark ? Color(white: 0.07) : Color(white: 0.86))
                write(render(view, scheme), to: folder.appendingPathComponent("\(shot.name)-\(suffix).png"))
            }
            if only != nil { continue }
            // A whole Settings tab without the panel around it, so nothing is below the fold.
            let t = Theme.of(scheme)
            func whole(
                _ name: String, _ tab: SettingsTab, model: PanelModel? = nil, service: ServiceModel = .hidden, runaway: GuardSettings = GuardSettings(),
                language: LanguageSetting = LanguageSetting(), loginItem: LoginItemStatus = .on
            ) {
                let view = SettingsView(
                    model: (model ?? working).settings, service: service, runaway: runaway, language: language, updates: sampleUpdates, loginItem: loginItem,
                    tab: tab, t: t,
                    actions: PanelActions())
                    .padding(16).frame(width: PanelView.size.width).background(t.panel)
                write(render(view, scheme), to: folder.appendingPathComponent("\(name)-\(suffix).png"))
            }
            for (name, available, checks, downloads) in [("on", true, true, true), ("off", true, false, false),
                                                        ("checks-only", true, true, false), ("dev", false, false, false)] {
                let updates = UpdateSettings(available: available, canCheck: available,
                                            preferences: UpdatePreferences(checks: checks, downloads: downloads),
                                            version: AppVersion(version: "0.1.0", build: 1))
                let section = SettingsView(model: working.settings, updates: updates, t: t, actions: PanelActions())
                    .updatesSection.padding(16).frame(width: PanelView.size.width).background(t.panel)
                write(render(section, scheme), to: folder.appendingPathComponent("settings-updates-\(name)-\(suffix).png"))
            }
            // "Donations" alone, without the rest of About.
            let donations = SettingsView(model: working.settings, t: t, actions: PanelActions())
                .donationsSection.padding(16).frame(width: PanelView.size.width).background(t.panel)
            write(render(donations, scheme), to: folder.appendingPathComponent("settings-donations-\(suffix).png"))
            for (name, runaway) in guards { whole("settings-runaway-\(name)", .processes, runaway: runaway) }
            for (name, language) in languages { whole("settings-language-\(name)", .general, language: language) }
            // Settings on a Mac without a battery: no charger notification, and only the power adapter's profile.
            for tab in [SettingsTab.general, .fans] { whole("settings-desktop-\(tab.rawValue)", tab, model: desktop) }
            for (name, status) in loginStates { whole("settings-login-\(name)", .general, loginItem: status) }
            // Remove at work, stopped with its reason, and done with a note: the whole About tab.
            for (name, model, service) in removalStates { whole("settings-whole-service-\(name)", .about, model: model, service: service) }
            for (name, service) in serviceStates { whole("settings-service-\(name)", .about, service: service) }
            whole("settings-whole-needs-update", .about, model: old, service: .make(state: .enabled, running: true, outdated: true))
        }
        if let only {
            print("Rendered \(shots.count * 2) images to \(folder.path), only \(only.joined(separator: ", "))")
            return
        }
        write(menuBar(overview.map(\.1.menu)), to: folder.appendingPathComponent("menu-bar.png"))
        let cupOn = KeepAwake.Snapshot(choice: .h1, state: .on, expires: now.addingTimeInterval(3600))
        let cups = [
            model([:], sample, awake: cupOn).menu,
            model(["average": 88.0, "reading": 89.0], smc([5777, 5777], manual: false, top: 89), awake: cupOn).menu,
            model(["manual": ["active": true, "percent": 60, "until": NSNull()]], sample, awake: cupOn).menu,
            model(nil, sample, awake: cupOn).menu,
            { var state = model([:], sample, quiet: .quiet, awake: cupOn).menu; state.badge = true; return state }(),
            model([:], sample, awake: KeepAwake.Snapshot(choice: .untilOff, state: .waiting)).menu,
        ]
        write(menuBar(cups), to: folder.appendingPathComponent("menu-bar-keep-awake.png"))
        // The plug after the number, after the cup and before a call's "1", in the number's colour; the triangle alone.
        let plugs = [
            model([:], sample, charger: plugOn).menu,
            model(["average": 88.0, "reading": 89.0], smc([5777, 5777], manual: false, top: 89), charger: plugOn).menu,
            model(["manual": ["active": true, "percent": 60, "until": NSNull()]], sample, awake: cupOn, charger: plugOn).menu,
            { var state = model([:], sample, quiet: .quiet, awake: cupOn, charger: plugOn).menu; state.badge = true; return state }(),
            model(nil, sample, charger: plugOn).menu,
        ]
        write(menuBar(plugs, cellWidth: 110), to: folder.appendingPathComponent("menu-bar-charger.png"))
        var manualAsking = asking.menu
        manualAsking.hand = true
        manualAsking.tone = .blue
        write(menuBar([overview[1].1.menu, asking.menu, manualAsking, quiet.menu]), to: folder.appendingPathComponent("menu-bar-call.png"))
        print("Rendered \((shots.count + guards.count + languages.count + loginStates.count + serviceStates.count + removalStates.count + 7) * 2 + 2) images to \(folder.path)")
    }

    // MARK: The documentation's images: readme-images.sh sizes them into docs/img

    /// The README hero, the panels the README and docs/guide show, and the menu bar states, light and dark. Every panel
    /// names sensors as on an M5 and the Processes tab shows Over time, which has no app icons: nothing comes from this Mac.
    static func readme(_ folder: URL) {
        let working = model([:], smc([4012, 3994], manual: true, top: 85.0))
        let notRunning = model(nil, smc([1357, 1462], manual: false, top: 84.1))
        let byApple = [["by_apple": true, "error": false], ["by_apple": true, "error": false]]
        let apple = model(
            ["profile": "apple", "profile_ac": "apple", "curve": NSNull(), "level": 0, "curve_level": 0, "target_rpm": 0, "fans": byApple,
             "average": 63.2, "reading": 64.0, "sensor": "TCMb"], smc([1357, 1462], manual: false, top: 64.0, key: "TCMb"))
        let maxCooling = model(
            ["average": 101.2, "reading": 105.8, "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "emergency", "updated": stamp - 3],
            smc([5104, 5512], manual: true, top: 105.8))
        let manual = model(
            ["average": 79.8, "reading": 80.6, "level": 2, "curve_level": 2, "updated": stamp - 1,
             "manual": ["active": true, "percent": 60, "until": stamp + 3492]], smc([4006, 4006], manual: true, top: 80.6), duration: .hour)
        var asking = working
        asking.call = CallCard(app: "Google Chrome")
        asking.menu.badge = true

        let m5 = PanelPreset()
        var week = m5
        week.historyRange = .week
        var overTime = m5
        overTime.processMode = .time
        overTime.processRange = .day
        let updates = UpdateSettings(available: true, canCheck: true, version: AppVersion(version: "0.1.0", build: 1))
        func panel(
            _ model: PanelModel, _ tab: PanelTab = .overview, _ preset: PanelPreset = m5, settings: SettingsTab? = nil,
            service: ServiceModel = .hidden, data: PanelData = PanelData(rings: rings, processes: processes)
        ) -> PanelView {
            var preset = preset
            preset.settingsTab = settings
            return PanelView(
                model: model, history: history, data: data, service: service, updates: updates,
                preset: preset, tab: tab, settings: settings != nil)
        }
        let battery = batteryShot("good", sample: smc([4012, 3994], manual: true, top: 85.0), end: 155, range: .hour, card: .good)
        let panels: [(String, PanelView)] = [
            ("overview", panel(working)),
            ("battery", panel(battery.model, .battery, battery.preset, data: battery.data)),
            ("energy", panel(model([:], smc([4012, 3994], manual: true, top: 85.0), awake: KeepAwake.Snapshot(
                choice: .h1, state: .on, expires: now.addingTimeInterval(3600)),
                charger: Charger.Snapshot(
                    state: .good, reading: Charger.Reading(pluggedIn: true, rated: 100, powerIn: 84.1, load: 20.9, battery: 63.2, charging: true, percent: 63),
                    advice: nil)), .energy)),
            ("history", panel(working, .history, week)),
            ("processes", panel(working, .processes, overTime)),
            ("overview-by-hand", panel(manual)),
            ("call-ask", panel(asking)),
            ("settings-general", panel(working, settings: .general)),
            ("settings-fans", panel(working, settings: .fans)),
            ("settings-processes", panel(working, settings: .processes)),
            ("settings-about", panel(working, settings: .about, service: .make(state: .enabled, running: true))),
            ("first-launch-approval", panel(notRunning, service: .make(state: .needsApproval, running: false))),
        ]
        let states: [(MenuBarState, String)] = [
            (apple.menu, String(localized: "Apple runs the fans")), (working.menu, String(localized: "fancurve runs the fans")),
            (maxCooling.menu, String(localized: "Max cooling")), (manual.menu, String(localized: "By hand")),
            (asking.menu, String(localized: "An app is using the microphone")), (notRunning.menu, String(localized: "fancurve isn’t running")),
        ]
        // Final widths in pixels: the hero 1800 (readme-images.sh makes it a JPEG), each panel with its shadow 600, the menu bar states 2x.
        let heroScale = 1800 / heroSize.width, panelScale = 600 / (PanelView.size.width + 2 * shadowMargin)
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            for (name, view) in panels {
                write(shadowed(render(view, scheme, scale: panelScale), scheme, scale: panelScale), to: folder.appendingPathComponent("\(name)-\(suffix).png"))
            }
            let heroPanels = [panel(working, .history, week), panel(working, .processes, overTime), panel(working)].map {
                render($0, scheme, scale: heroScale)
            }
            write(hero(heroPanels, item: working.menu, scheme, scale: heroScale), to: folder.appendingPathComponent("hero-\(suffix).png"))
            write(menuStates(states, scheme), to: folder.appendingPathComponent("menu-bar-\(suffix).png"))
        }
        if let icon = ProcessInfo.processInfo.environment["FAN_MONITOR_ICON"].flatMap({ NSImage(contentsOfFile: $0) }) {
            write(socialPreview(panel: render(panel(working), .light, scale: 0.9), icon: icon), to: folder.appendingPathComponent("social-preview.png"))
        }
        print("Rendered \((panels.count + 2) * 2) documentation images to \(folder.path)")
    }

    /// GitHub's social preview, 1280×640 px with the text and the panel inside the central 1200×600: the icon, the name and a
    /// line of the README over the light hero's gradient, with the Overview panel at the right. `icon` is the app icon at 512 pt or more.
    static func socialPreview(panel: NSBitmapImageRep, icon: NSImage) -> NSBitmapImageRep {
        let size = NSSize(width: 1280, height: 640)
        let text = srgb(0x1C1C1E), quiet = srgb(0x57606A)
        panel.size = NSSize(width: panel.pixelsWide, height: panel.pixelsHigh)
        return canvas(size, scale: 1) {
            NSGradient(starting: srgb(0xFAD9BF), ending: srgb(0xE6C9E2))!.draw(in: NSRect(origin: .zero, size: size), angle: -90)
            drawPanel(panel, at: NSPoint(x: 1240 - panel.size.width, y: (size.height - panel.size.height) / 2), .light)
            icon.draw(in: NSRect(x: 80, y: 340, width: 170, height: 170), from: .zero, operation: .sourceOver, fraction: 1)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 6
            NSAttributedString(string: "Fan Monitor", attributes: [.font: NSFont.systemFont(ofSize: 84, weight: .bold), .foregroundColor: text])
                .draw(at: NSPoint(x: 76, y: 236))
            NSAttributedString(
                string: "A menu bar fan control for Apple Silicon Macs: the fans start earlier than macOS starts them, also in Power Nap.",
                attributes: [.font: NSFont.systemFont(ofSize: 31, weight: .regular), .foregroundColor: quiet, .paragraphStyle: paragraph])
                .draw(in: NSRect(x: 80, y: 80, width: 690, height: 140))
        }
    }

    static func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// A transparent bitmap of `size` points at `scale` pixels each, drawn by `body` with the origin at the bottom left.
    static func canvas(_ size: NSSize, scale: Double = 2, _ body: () -> Void) -> NSBitmapImageRep {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded()), pixelsHigh: Int((size.height * scale).rounded()), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        body()
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    /// A panel drawn with the shadow it casts under the menu bar.
    static func drawPanel(_ panel: NSBitmapImageRep, at origin: NSPoint, _ scheme: ColorScheme) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(scheme == .dark ? 0.55 : 0.2)
        shadow.shadowBlurRadius = 18
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        shadow.set()
        panel.draw(in: NSRect(origin: origin, size: panel.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    static let shadowMargin = 24.0

    static func shadowed(_ panel: NSBitmapImageRep, _ scheme: ColorScheme, scale: Double) -> NSBitmapImageRep {
        canvas(NSSize(width: panel.size.width + shadowMargin * 2, height: panel.size.height + shadowMargin * 2), scale: scale) {
            drawPanel(panel, at: NSPoint(x: shadowMargin, y: shadowMargin), scheme)
        }
    }

    /// Three panels side by side under a strip of menu bar.
    static let heroSize = NSSize(width: 40 * 2 + PanelView.size.width * 3 + 28 * 2, height: 24 + 8 + PanelView.size.height + 36)

    /// The menu bar item over Overview, beside History and Processes, on a plain gradient.
    static func hero(_ panels: [NSBitmapImageRep], item: MenuBarState, _ scheme: ColorScheme, scale: Double) -> NSBitmapImageRep {
        let dark = scheme == .dark
        let margin = 40.0, gap = 28.0, bar = 24.0, panelSize = PanelView.size, size = heroSize
        let text = dark ? srgb(0xF5F5F7) : srgb(0x1C1C1E)
        return canvas(size, scale: scale) {
            NSGradient(starting: dark ? srgb(0x3B2418) : srgb(0xFAD9BF), ending: dark ? srgb(0x121016) : srgb(0xE6C9E2))!
                .draw(in: NSRect(origin: .zero, size: size), angle: -90)
            (dark ? NSColor.black.withAlphaComponent(0.35) : NSColor.white.withAlphaComponent(0.5)).setFill()
            NSRect(x: 0, y: size.height - bar, width: size.width, height: bar).fill()
            for (index, panel) in panels.enumerated() {
                drawPanel(panel, at: NSPoint(x: margin + Double(index) * (panelSize.width + gap), y: 36), scheme)
            }
            // The item centred over the last panel, highlighted as when its panel is open.
            let title = MenuBarLabel.title(item, dark: dark, plain: text)
            let image = MenuBarLabel.image(item, title: title)
            let imageWidth = image.map { 13 * $0.size.width / max($0.size.height, 1) } ?? 0
            let width = title.size().width + (image == nil ? 0 : imageWidth + 4)
            let centre = margin + Double(panels.count - 1) * (panelSize.width + gap) + panelSize.width / 2
            let middle = size.height - bar / 2
            (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.1)).setFill()
            NSBezierPath(roundedRect: NSRect(x: centre - width / 2 - 8, y: middle - 10, width: width + 16, height: 20), xRadius: 6, yRadius: 6).fill()
            title.draw(at: NSPoint(x: centre - width / 2, y: middle - title.size().height / 2))
            image?.draw(in: NSRect(x: centre - width / 2 + title.size().width + 4, y: middle - 6.5, width: imageWidth, height: 13))
            // Wi-Fi, battery and the sample's own time at the right end, as macOS draws them.
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_GB")
            formatter.dateFormat = "EEE d MMM  HH:mm"
            let clock = NSAttributedString(
                string: formatter.string(from: now), attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: text])
            var x = size.width - 14 - clock.size().width
            clock.draw(at: NSPoint(x: x, y: middle - clock.size().height / 2))
            for name in ["battery.75percent", "wifi"] {
                guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [text])))
                else { continue }
                x -= 16 + symbol.size.width
                symbol.draw(in: NSRect(x: x, y: middle - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height))
            }
        }
    }

    /// Each menu bar state on a piece of menu bar, with what it means under it.
    static func menuStates(_ states: [(MenuBarState, String)], _ scheme: ColorScheme) -> NSBitmapImageRep {
        let dark = scheme == .dark
        let cell = NSSize(width: 150, height: 72)
        let text = dark ? srgb(0xF5F5F7) : srgb(0x1C1C1E)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return canvas(NSSize(width: cell.width * Double(states.count), height: cell.height)) {
            for (column, (state, caption)) in states.enumerated() {
                let centre = cell.width * (Double(column) + 0.5)
                let chip = NSRect(x: centre - 46, y: cell.height - 34, width: 92, height: 28)
                (dark ? srgb(0x2A2B31) : srgb(0xE9EAEF)).setFill()
                NSBezierPath(roundedRect: chip, xRadius: 7, yRadius: 7).fill()
                let title = MenuBarLabel.title(state, dark: dark, plain: text)
                var image = MenuBarLabel.image(state, title: title)
                if state.warning { image = MenuBarLabel.warningImage?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [text])) }
                let imageWidth = image.map { 13 * $0.size.width / max($0.size.height, 1) } ?? 0
                let width = title.size().width + (image == nil ? 0 : imageWidth + 4)
                title.draw(at: NSPoint(x: centre - width / 2, y: chip.midY - title.size().height / 2))
                image?.draw(in: NSRect(x: centre - width / 2 + title.size().width + 4, y: chip.midY - 6.5, width: imageWidth, height: 13))
                NSAttributedString(string: caption, attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: dark ? srgb(0x9198A1) : srgb(0x57606A), .paragraphStyle: paragraph,
                ]).draw(in: NSRect(x: centre - cell.width / 2 + 6, y: 0, width: cell.width - 12, height: chip.minY - 4))
            }
        }
    }

    /// Overview, History and Processes from a running daemon: FANCURVE_STATUS, FANCURVE_SOCKET and FANCURVE_DB say where.
    /// The daemon's clock may not be this Mac's (the simulator's runs ahead), so "now" is the status file's time.
    static func live(_ folder: URL) {
        guard let data = FileManager.default.contents(atPath: FancurveStatus.path),
              let updated = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["updated"] as? Double else {
            fatalError("no status file at \(FancurveStatus.path)")
        }
        let now = Date(timeIntervalSince1970: updated + 1)
        let status = FancurveStatus.current(from: data, now: now)
        let rings = RingData(temps5s: RingFile.temps5s(), temps1m: RingFile.temps1m(), events: RingFile.events(), procs: RingFile.procs())
        let processes = try? DaemonClient.exchange(path: DaemonClient().path, line: "procs")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snapshot = processes.flatMap { try? decoder.decode(ProcessSnapshot.self, from: Data($0.utf8)) }
        // The fans come from the last record: only the daemon talks to the (simulated) SMC. The status has no limits, so
        // these are the simulator's, in Tests/Integration/live_main.c (until 9 Dec 2026 they said 5,700 and 6,100 here,
        // which the levels follow now: the panel would have shown other speeds than the daemon's).
        let last = rings.temps5s.last
        let fans = zip(last?.fans ?? [0, 0], [(1200.0, 5777.0), (1300, 5777)]).map {
            FanReading(current: $0, target: $0, minimum: $1.0, maximum: $1.1, isManual: (last?.targetRpm ?? 0) != 0)
        }
        let reading = status?.reading ?? 0
        let smc = SMCSample(fans: fans, sensors: [SensorReading(key: status?.sensor ?? "TVD0", value: reading)])
        let model = PanelModel.make(status: status, smc: smc, fallbackCurve: .standard, now: now)
        let panelData = PanelData(rings: rings, processes: snapshot)
        let shots: [(String, PanelTab, PanelPreset)] = [
            ("overview", .overview, PanelPreset()), ("history-10min", .history, PanelPreset()),
            ("history-1h", .history, PanelPreset(historyRange: .hour)), ("processes-now", .processes, PanelPreset()),
            ("processes-time-1h", .processes, PanelPreset(processMode: .time)),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, tab, preset) in shots {
                let view = PanelView(model: model, history: History(), data: panelData, preset: preset, tab: tab).padding(20)
                    .background(scheme == .dark ? Color(white: 0.07) : Color(white: 0.86))
                write(render(view, scheme), to: folder.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
        print("Rendered \(shots.count * 2) live images to \(folder.path): status \(status == nil ? "missing" : "ok"), "
            + "\(snapshot?.processes.count ?? -1) processes, \(rings.temps5s.count)/\(rings.temps1m.count)/\(rings.events.count)/\(rings.procs.count) ring records")
    }

    /// `scale`: pixels per point. The documentation's images are drawn at their final size, which keeps text sharp
    /// and the files small; resizing them afterwards blurs both.
    static func render(_ view: some View, _ scheme: ColorScheme, scale: Double = 2) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * scale).rounded()), pixelsHigh: Int((host.bounds.height * scale).rounded()),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// One row per appearance, one item per state, on the menu bar colours of the design.
    static func menuBar(_ states: [MenuBarState], cellWidth: Double = 70) -> NSBitmapImageRep {
        let cell = NSSize(width: cellWidth, height: 28)
        let size = NSSize(width: cell.width * Double(states.count), height: cell.height * 2)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        for (row, dark) in [false, true].enumerated() {
            let text = dark ? NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1) : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
            (dark ? NSColor(srgbRed: 0.12, green: 0.125, blue: 0.15, alpha: 1) : NSColor(srgbRed: 0.914, green: 0.918, blue: 0.937, alpha: 1)).setFill()
            let y = size.height - cell.height * Double(row + 1)
            NSRect(x: 0, y: y, width: size.width, height: cell.height).fill()
            for (column, state) in states.enumerated() {
                let title = MenuBarLabel.title(state, dark: dark, plain: text)
                var image = MenuBarLabel.image(state, title: title)
                if state.warning { image = MenuBarLabel.warningImage?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [text])) }
                else if image?.isTemplate == true { image = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [text])) }
                let imageWidth = image.map { 13 * $0.size.width / max($0.size.height, 1) } ?? 0
                let width = title.size().width + (image == nil ? 0 : imageWidth + 4)
                let x = cell.width * Double(column) + (cell.width - width) / 2
                title.draw(at: NSPoint(x: x, y: y + (cell.height - title.size().height) / 2))
                image?.draw(in: NSRect(x: x + title.size().width + 4, y: y + (cell.height - 13) / 2, width: imageWidth, height: 13))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    static func write(_ bitmap: NSBitmapImageRep, to url: URL) {
        try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
}
