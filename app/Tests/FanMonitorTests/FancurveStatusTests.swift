import Foundation
import Testing
@testable import FanMonitor

struct FancurveStatusTests {
    @Test func `parses the contract example`() throws {
        let status = try #require(Samples.status())
        #expect(status.state == .running)
        #expect(status.average == 84.1)
        #expect(status.reading == 93.9)
        #expect(status.sensor == "TVD0")
        #expect(status.level == 3)
        #expect(status.targetRpm == 4000)
        #expect(status.reason == .curve)
        #expect(status.downIn == nil)
        #expect(status.curve == .standard)
        #expect(status.fans == [.init(byApple: false, error: false), .init(byApple: false, error: false)])
    }

    @Test func `version 1 has none of the new fields`() throws {
        let status = try #require(Samples.status())
        #expect(status.v2 == nil)
        #expect(status.manual == nil)
        #expect(status.profileRunsFans)
    }

    @Test func `reads the battery temperature and the lid and an older daemon has neither`() throws {
        let read = try #require(Samples.status(Samples.v2([
            "battery_temp": 31.5, "lid": ["closed": true, "causes_sleep": false, "sleep_disabled": NSNull()],
        ]))?.v2)
        #expect(read.batteryTemp == 31.5 && read.lid == .init(closed: true, causesSleep: false, sleepDisabled: nil))
        let older = try #require(Samples.status(Samples.v2())?.v2)
        #expect(older.batteryTemp == nil && older.lid == nil)
        let odd = try #require(Samples.status(Samples.v2(["lid": ["closed": "yes", "causes_sleep": 1]]))?.v2)
        #expect(odd.lid == .init())
    }

    @Test func `parses version 2`() throws {
        let until = Samples.now.timeIntervalSince1970 + 900
        let status = try #require(Samples.status(Samples.v2([
            "power_source": "battery", "profile": "aggressive", "profile_battery": "aggressive",
            "manual": ["active": true, "percent": 60, "until": until], "keep_awake": ["enabled": true, "active": false],
            "event": ["seq": 7, "type": "manual_on", "time": 1_764_679_000.5],
        ])))
        let v2 = try #require(status.v2)
        #expect(v2.powerSource == .battery)
        #expect(v2.profile == .aggressive && v2.profileAc == .moderate && v2.profileBattery == .aggressive)
        #expect(v2.manual == .init(active: true, percent: 60, until: until))
        #expect(status.manual?.percent == 60)
        #expect(v2.keepAwake == .init(enabled: true, active: false))
        #expect(v2.event == .init(seq: 7, type: "manual_on", time: 1_764_679_000.5))
        #expect(v2.energyMode?.error == nil)
        #expect(status.curve == .standard)
    }

    @Test func `a null curve means an Apple profile`() throws {
        let status = try #require(Samples.status(Samples.v2(["profile": "apple", "profile_ac": "apple", "curve": NSNull()])))
        #expect(status.curve == nil)
        #expect(status.v2?.profile == .apple)
        #expect(!status.profileRunsFans)
        #expect(!status.isSafetyMaximum)
    }

    @Test func `an energy mode error is kept`() throws {
        let status = try #require(Samples.status(Samples.v2(["energy_mode": ["ac": 2, "battery": 0, "error": "powermode refused"]])))
        #expect(status.v2?.energyMode?.error == "powermode refused")
    }

    /// (9 Dec 2026) not_turning: optional, per fan. Absent, false or not a boolean reads as false, and never drops the status.
    @Test func `a fan that is not turning decodes when absent, false, true or malformed`() throws {
        func flags(_ value: Any?) throws -> [Bool] {
            var second: [String: Any] = ["by_apple": false, "error": false]
            second["not_turning"] = value
            return try #require(Samples.status(["fans": [["by_apple": false, "error": false], second]])).fans.map(\.notTurning)
        }
        #expect(try flags(nil) == [false, false])
        #expect(try flags(false) == [false, false])
        #expect(try flags(true) == [false, true])
        for malformed: Any in ["true", 1, NSNull(), [true], ["value": true]] {
            #expect(try flags(malformed) == [false, false], "\(malformed)")
        }
        let status = try #require(Samples.status(["fans": [["by_apple": true, "error": true, "not_turning": true]]]))
        #expect(status.fans == [.init(byApple: true, error: true, notTurning: true)])
    }

    /// (10 Dec 2026) fans_by, fans_by_until and by_nobody: optional. Absent, a word this app does not know or a value of
    /// another kind reads as absent, and never drops the status; the time only with macos.
    @Test func `who has the fans decodes the four words and nothing else`() throws {
        func who(_ value: Any?, until: Any? = 1_764_680_482.0) throws -> (FancurveStatus.FansBy?, Double?) {
            var changes: [String: Any] = [:]
            changes["fans_by"] = value
            changes["fans_by_until"] = until
            let status = try #require(Samples.status(Samples.v2(changes)))
            return (status.fansBy, status.fansByUntil)
        }
        #expect(try who(nil) == (nil, nil))
        #expect(try who("limits") == (.limits, nil))
        #expect(try who("macos") == (.macos, 1_764_680_482))
        #expect(try who("macos", until: nil) == (.macos, nil))
        #expect(try who("macos", until: "soon") == (.macos, nil))
        #expect(try who("max_held") == (.maxHeld, nil))
        #expect(try who("nobody") == (.nobody, nil))
        for unknown: Any in ["someone", "MACOS", "", 1, true, NSNull(), ["macos"], ["who": "macos"]] {
            #expect(try who(unknown) == (nil, nil), "\(unknown)")
        }
        #expect(try #require(Samples.status(Samples.v2(["fans_by": "limits"]))).fansWithApple)
        #expect(try #require(Samples.status(Samples.v2(["fans_by": "macos"]))).fansWithApple)
        #expect(try !#require(Samples.status(Samples.v2(["fans_by": "nobody"]))).fansWithApple)
        // (10 Dec 2026, review) without the word, every fan saying it is not driven (no_limits, in error) is the same;
        // some of them, or not in error (not asked to drive them), is not
        let none: [[String: Any]] = [["by_apple": false, "error": true, "no_limits": true], ["by_apple": false, "error": true, "no_limits": true]]
        #expect(try #require(Samples.status(["fans": none])).fansWithApple)
        #expect(try !#require(Samples.status(["fans": [none[0], ["by_apple": false, "error": true]]])).fansWithApple)
        #expect(try !#require(Samples.status(["fans": [["by_apple": false, "error": false, "no_limits": true]]])).fansWithApple)
        #expect(try !#require(Samples.status(["fans": [] as [Any]])).fansWithApple)
        #expect(try !#require(Samples.status(Samples.v2(["fans_by": "nobody", "fans": none]))).fansWithApple)
        // What the card and the notification say: the word, or limits for every fan not driven without it
        #expect(try #require(Samples.status(["fans": none])).whoHasFans == .limits)
        #expect(try #require(Samples.status(Samples.v2(["fans_by": "max_held", "fans": none]))).whoHasFans == .maxHeld)
        #expect(try #require(Samples.status(["fans": [none[0], ["by_apple": false, "error": true]]])).whoHasFans == nil)
        // by_nobody: per fan, true or nothing
        for (value, read): (Any, Bool) in [(true, true), (false, false), ("true", false), (1, false), (NSNull(), false)] {
            let status = try #require(Samples.status(["fans": [["by_apple": false, "error": true, "by_nobody": value]]]))
            #expect(status.fans.map(\.byNobody) == [read], "\(value)")
        }
    }

    /// (9 Dec 2026) energy_high_power: optional, per source, and never a reason to drop the whole status.
    @Test func `whether a source has High Power decodes with and without the key`() throws {
        let both = try #require(Samples.status(Samples.v2(["energy_high_power": ["ac": false, "battery": true]])))
        #expect(both.v2?.energyHighPower == StatusV2.EnergyHighPower(ac: false, battery: true))
        #expect(both.v2?.energyHighPower?.has(on: .ac) == false && both.v2?.energyHighPower?.has(on: .battery) == true)
        let unread = try #require(Samples.status(Samples.v2(["energy_high_power": ["ac": NSNull(), "battery": NSNull()]])))
        #expect(unread.v2?.energyHighPower?.has(on: .ac) == nil && unread.v2?.energyHighPower?.has(on: .battery) == nil)
        let older = try #require(Samples.status(Samples.v2()))
        #expect(older.v2 != nil && older.v2?.energyHighPower == nil)
        for odd: Any in [["ac": "false", "battery": 1], "false", [false, true], NSNull()] {
            let status = try #require(Samples.status(Samples.v2(["energy_high_power": odd])))
            #expect(status.v2 != nil && status.v2?.energyHighPower?.has(on: .ac) == nil, "\(odd)")
        }
    }

    @Test func `quiet low power since and the mode a call holds decode with and without the keys`() throws {
        let call: [String: Any] = ["active": true, "until": 1_764_680_150.0]
        let hot = try #require(Samples.status(Samples.v2([
            "quiet": call.merging(["low_power_since": 1_764_680_000.5]) { $1 },
            "energy_override": ["ac": ["by": "quiet", "after": 2, "released": false, "mode": 1], "battery": NSNull()],
        ])))
        #expect(hot.v2?.quiet?.lowPowerSince == 1_764_680_000.5)
        #expect(hot.v2?.energyOverride?.owner(of: .ac)?.mode == 1)
        let cold = try #require(Samples.status(Samples.v2(["quiet": call.merging(["low_power_since": NSNull()]) { $1 }])))
        #expect(cold.v2?.quiet?.lowPowerSince == nil && cold.v2?.isQuiet == true)
        // A daemon from before the keys.
        let older = try #require(Samples.status(Samples.v2([
            "quiet": call, "energy_override": ["ac": ["by": "quiet", "after": 2], "battery": NSNull()],
        ])))
        #expect(older.v2 != nil && older.v2?.quiet?.lowPowerSince == nil && older.v2?.energyOverride?.owner(of: .ac)?.mode == nil)
        // Released: the key is absent and the owner is gone.
        let released = try #require(Samples.status(Samples.v2([
            "energy_override": ["ac": ["by": "quiet", "after": 2, "released": true], "battery": NSNull()],
        ])))
        #expect(released.v2?.energyOverride?.owner(of: .ac) == nil)
    }

    @Test func `version 2 fields the app cannot read fall back to version 1`() throws {
        let status = try #require(Samples.status(Samples.v2(["profile": "turbo"])))
        #expect(status.v2 == nil)
        #expect(status.average == 84.1)
    }

    @Test func `a reason the app does not know still parses`() throws {
        let status = try #require(Samples.status(Samples.v2(["reason": "turbo"])))
        #expect(status.reason == .other)
        #expect(!status.isSafetyMaximum)
    }

    @Test(arguments: [("curve", false), ("manual", false), ("apple", false), ("sensors", true), ("emergency", true)])
    func `the five reasons of version 2 parse`(reason: String, maximum: Bool) throws {
        let status = try #require(Samples.status(Samples.v2(["reason": reason, "level": maximum ? 6 : 3])))
        #expect(status.reason.rawValue == reason)
        #expect(status.isSafetyMaximum == maximum)
    }

    @Test func `the hold of a pending drop parses and is absent in version 1`() throws {
        #expect(try #require(Samples.status(Samples.v2(["down_in": 40, "down_to_rpm": 0, "down_hold": 60]))).downHold == 60)
        #expect(try #require(Samples.status(["down_in": 130, "down_to_rpm": 3200])).downHold == nil)
    }

    @Test func `an absent power source reads as energy mode minus one and no event as seq 0`() throws {
        let status = try #require(Samples.status(Samples.v2([
            "energy_mode": ["ac": 0, "battery": -1, "error": "no powermode for battery"], "event": ["seq": 0, "type": "", "time": 0.0],
        ])))
        #expect(status.v2?.energyMode?.error == "no powermode for battery")
        #expect(status.v2?.event == .init(seq: 0, type: "", time: 0))
    }

    @Test func `null average and reading parse while measuring`() throws {
        let status = try #require(Samples.status(["warming": true, "warm_readings": 3, "average": NSNull(), "reading": NSNull()]))
        #expect(status.warming)
        #expect(status.warmReadings == 3)
        #expect(status.average == nil)
        #expect(status.reading == nil)
    }

    @Test func `countdown fields parse`() throws {
        let status = try #require(Samples.status(["down_in": 130, "down_to_rpm": 3200]))
        #expect(status.downIn == 130)
        #expect(status.downToRpm == 3200)
    }

    @Test func `a missing or broken file means not running`() {
        #expect(FancurveStatus.current(from: nil, now: Samples.now) == nil)
        #expect(FancurveStatus.current(from: Data("{".utf8), now: Samples.now) == nil)
        #expect(FancurveStatus.current(from: Data("{}".utf8), now: Samples.now) == nil)
    }

    @Test func `stopped means not running and asleep does not`() {
        #expect(Samples.status(["state": "stopped"]) == nil)
        #expect(Samples.status(["state": "asleep"]) != nil)
    }

    @Test(arguments: [(15.0, true), (15.5, false), (3600.0, false)])
    func `a status older than 15 s means not running`(age: Double, running: Bool) {
        let data = Samples.json(["updated": Samples.now.timeIntervalSince1970 - age])
        #expect((FancurveStatus.current(from: data, now: Samples.now) != nil) == running)
    }

    @Test func `the path can be overridden for development`() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fancurve-\(UUID().uuidString).json")
        try Samples.json(["updated": Date.now.timeIntervalSince1970]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        setenv("FANCURVE_STATUS", file.path, 1)
        defer { unsetenv("FANCURVE_STATUS") }
        #expect(FancurveStatus.path == file.path)
        #expect(FancurveStatus.load(now: .now)?.sensor == "TVD0")
    }

    @Test(arguments: [(50.0, 0), (68.0, 1), (84.1, 3), (93.9, 4), (94.0, 5), (120.0, 5)])
    func `the curve maps a temperature to its level`(temperature: Double, level: Int) {
        #expect(Curve.standard.level(for: temperature) == level)
    }

    @Test(arguments: [(0.0, true), (9.9, true), (10.0, false), (-1.0, false)])
    func `a status written before the wake counts as fancurve waking for 10 s`(sinceWake: Double, running: Bool) {
        let wokeAt = Samples.now.addingTimeInterval(-sinceWake)
        let beforeSleep = Samples.json(["updated": wokeAt.timeIntervalSince1970 - 3600])
        #expect((FancurveStatus.current(from: beforeSleep, now: Samples.now, wokeAt: wokeAt) != nil) == running)
        #expect(FancurveStatus.current(from: beforeSleep, now: Samples.now) == nil)
    }

    @Test func `a stopped service or a file written after the wake is judged as always`() {
        let wokeAt = Samples.now.addingTimeInterval(-2)
        let stopped = Samples.json(["updated": wokeAt.timeIntervalSince1970 - 3600, "state": "stopped"])
        #expect(FancurveStatus.current(from: stopped, now: Samples.now, wokeAt: wokeAt) == nil)
        let afterWake = Samples.json(["updated": wokeAt.timeIntervalSince1970 + 1])
        #expect(FancurveStatus.current(from: afterWake, now: Samples.now, wokeAt: wokeAt) != nil)
    }
}

/// (7 Dec) After every wake the app read the file written before the sleep, said "not running" for 5 s, then "ready".
@MainActor
struct WakeTests {
    private final class File: @unchecked Sendable {
        var data = Data()
        func write(updated: Date) { data = Samples.json(Samples.v2(["updated": updated.timeIntervalSince1970])) }
    }

    private func store(_ file: File) -> MonitorStore {
        MonitorStore(sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
                     loadStatus: { FancurveStatus.current(from: file.data, now: $0, wokeAt: $1) }, handback: { .init(modes: [0, 0], ftst: 0) })
    }

    @Test func `after a wake the status from before the sleep is the service waking and not a stopped one`() async {
        let file = File(), woke = Date.now
        file.write(updated: woke.addingTimeInterval(-1))
        let store = store(file)
        await store.tick(now: woke)
        #expect(store.model.link != .notRunning)
        file.write(updated: woke.addingTimeInterval(-3600))
        store.didWake(now: woke)
        await store.tick(now: woke.addingTimeInterval(0.5))
        #expect(store.model.link != .notRunning)
        await store.tick(now: woke.addingTimeInterval(FancurveStatus.wakeGrace))
        #expect(store.model.link == .notRunning)
    }

    // (review 6) With no fancurve running, who has the fans is what the SMC reads each tick (`FanHandback.owner`), never
    // a status file; while one runs the SMC isn't asked.
    private final class SMC: @unchecked Sendable {
        var reading = FanHandback.Reading(modes: [0, 0], ftst: 0)
        var reads = 0
    }

    @Test func `with no fancurve running the card says who has the fans as the SMC reads them`() async {
        let file = File(), smc = SMC(), now = Date.now
        let store = MonitorStore(sample: { _ in Samples.smc(manual: false, rpm: 1800) }, detector: SilentDetector(),
                                 client: DaemonClient(path: "/dev/null"),
                                 loadStatus: { FancurveStatus.current(from: file.data, now: $0, wokeAt: $1) },
                                 handback: { smc.reads += 1; return smc.reading })
        file.write(updated: now)
        await store.tick(now: now)
        #expect(store.model.link != .notRunning && smc.reads == 0)
        // Stopped with Ftst stuck (fans_by max_held in its last status): only the SMC counts
        file.data = Samples.json(Samples.v2(["state": "stopped", "updated": now.timeIntervalSince1970, "fans_by": "max_held"]))
        await store.tick(now: now.addingTimeInterval(1))
        #expect(smc.reads == 1 && store.model.card.detail.hasPrefix("Apple controls the fans.") && store.model.menu.tone == .plain)
        // (review 9) never red without fancurve: it alone knows whether a fan is driven
        smc.reading = FanHandback.Reading(modes: [1, 0], ftst: 1)
        await store.tick(now: now.addingTimeInterval(2))
        #expect(store.model.card.title == "fancurve isn’t running" && store.model.menu.tone == .plain)
        #expect(store.model.card.detail.hasPrefix("A fan is set manually: by another app, or left by fancurve."))
        smc.reading = FanHandback.Reading(modes: [0, 0], ftst: 1)
        await store.tick(now: now.addingTimeInterval(3))
        #expect(store.model.card.detail.hasPrefix("macOS can’t take the fans back right now: something holds them."))
    }

    /// The loop's sleep ran out during the sleep: a tick read the old file before the wake notice got through.
    @Test func `a tick between the wake and its notice does not cost the grace`() async {
        let file = File(), woke = Date.now
        file.write(updated: woke.addingTimeInterval(-1))
        let store = store(file)
        await store.tick(now: woke)
        store.willSleep()
        file.write(updated: woke.addingTimeInterval(-3600))
        await store.tick(now: woke)
        #expect(store.model.link == .notRunning)
        store.didWake(now: woke)
        await store.tick(now: woke.addingTimeInterval(0.5))
        #expect(store.model.link != .notRunning && store.statusFromBeforeWake)
        file.write(updated: woke.addingTimeInterval(2))
        await store.tick(now: woke.addingTimeInterval(2.5))
        #expect(store.model.link != .notRunning && !store.statusFromBeforeWake)
    }

    @Test func `a wake with no service running before it gives no grace`() async {
        let file = File(), woke = Date.now
        let store = store(file)
        await store.tick(now: woke)
        file.write(updated: woke.addingTimeInterval(-3600))
        store.didWake(now: woke)
        await store.tick(now: woke.addingTimeInterval(0.5))
        #expect(store.model.link == .notRunning)
    }
}
