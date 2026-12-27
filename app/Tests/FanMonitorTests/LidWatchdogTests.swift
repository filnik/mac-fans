import Foundation
import Testing
@testable import FanMonitor

struct LidWatchdogTests {
    @Test func releaseOnlyWhenLidSafeguardsAreResponsible() {
        #expect(!LidWatchdog.releaseKeepAwake(engaged: false, fresh: false, failed: true, level: 2))
        #expect(!LidWatchdog.releaseKeepAwake(engaged: true, fresh: true, failed: false, level: 1))
        #expect(LidWatchdog.releaseKeepAwake(engaged: true, fresh: false, failed: false, level: 0))
        #expect(LidWatchdog.releaseKeepAwake(engaged: true, fresh: true, failed: true, level: 0))
        #expect(LidWatchdog.releaseKeepAwake(engaged: true, fresh: true, failed: false, level: 2))
        #expect(LidWatchdog.releaseKeepAwake(engaged: true, fresh: true, failed: false, level: 3))
    }
}

extension LidWatchdogTests {
    @MainActor
    @Test(arguments: [false, true])
    func cleanStopOrRemoveResumesKeepAwake(removed: Bool) async throws {
        let suite = "lid-watchdog-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = FakeAwakeBackend()
        let engaged: [String: Any] = ["enabled": true, "armed": false, "regime": true, "level": 2,
                                      "latched": true, "threshold": 90]
        var status = Samples.status(Samples.v2(["lid_awake": engaged]))
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
                                 defaults: defaults, loadStatus: { _, _ in status },
                                 handback: { FanHandback.Reading(modes: [0], ftst: 0) }, awake: backend,
                                 charger: FakeChargerBackend())
        defer { store.shutdown() }
        store.awake.choose(.untilOff)
        await store.tick(now: Samples.now)
        #expect(store.awake.snapshot.state == .paused(.safeguard))
        #expect(!backend.held.system)

        if removed {
            store.serviceNotInstalled = { true }
        } else {
            let data = Samples.json(Samples.v2(["state": "stopped", "lid_awake": engaged]))
            #expect(FancurveStatus.current(from: data, now: Samples.now) == nil)
            status = try #require(FancurveStatus.current(from: data, now: Samples.now, includingStopped: true))
        }
        await store.tick(now: Samples.now)
        #expect(store.awake.snapshot.state == .on)
        #expect(backend.held.system)
    }

    /// What fancurve publishes after an L2 sleep for heat.
    private func slept(at sleptAt: Double, wokeAt: Double?, closed: Bool = false) -> FancurveStatus? {
        var lid: [String: Any] = ["enabled": true, "armed": false, "regime": closed, "level": closed ? 2 : 0,
                                  "latched": closed, "threshold": 90, "slept_at": sleptAt, "slept_for_heat": true]
        if let wokeAt { lid["woke_at"] = wokeAt }
        return Samples.status(Samples.v2(["lid": ["closed": closed, "causes_sleep": true, "sleep_disabled": false],
                                          "lid_awake": lid]))
    }

    @Test func `a night asleep for heat is told once when the lid is no longer closed`() throws {
        let now = Samples.now, woke = now.timeIntervalSince1970 - 5, start = woke - 9 * 3600
        let closed = try #require(slept(at: start, wokeAt: woke, closed: true)?.v2)
        #expect(LidNotice.sleepToTell(closed, told: 0, now: now) == nil)
        let open = try #require(slept(at: start, wokeAt: woke)?.v2)
        #expect(LidNotice.sleepToTell(open, told: 0, now: now) == start)
        #expect(LidNotice.sleepToTell(open, told: start, now: now) == nil)
        #expect(LidNotice.sleepToTell(open, told: 0, now: Date(timeIntervalSince1970: woke + 899)) == start)
        #expect(LidNotice.sleepToTell(open, told: 0, now: Date(timeIntervalSince1970: woke + 900)) == nil)
    }

    /// The ladder on a closed Mac (or an open one, without the regime), with the time of L1 when it is there.
    private func ladder(regime: Bool = true, l1 time: Double? = nil, lowPower: Bool = true) throws -> StatusV2 {
        var lid: [String: Any] = ["enabled": true, "armed": true, "regime": regime, "level": time == nil ? 0 : 1,
                                  "latched": false, "threshold": 90]
        if let time { lid["trip"] = ["reason": "spike", "time": time] }
        return try #require(Samples.status(Samples.v2(["lid_awake": lid,
                                                       "energy_mode": ["ac": lowPower ? 1 : 0, "battery": 0]]))?.v2)
    }

    @Test func `Low Power on a closed Mac is told once per closing even when L1 ends and comes back`() throws {
        var notices = LidLowPowerNotices()
        #expect(notices.update(try ladder(l1: 100, lowPower: false), last: 0) == nil)
        #expect(notices.update(try ladder(l1: 100), last: 0) == 100)
        #expect(notices.update(try ladder(l1: 100), last: 100) == nil)
        for peak in 1...20 {
            #expect(notices.update(try ladder(), last: 100) == nil)
            #expect(notices.update(try ladder(l1: 100 + 70 * Double(peak)), last: 100) == nil)
        }
        #expect(notices.update(try ladder(regime: false), last: 100) == nil)
        #expect(notices.update(try ladder(l1: 100), last: 100) == nil)
        #expect(notices.update(try ladder(l1: 9000), last: 100) == 9000)
    }

    @Test func `the sleep notice says when the Mac slept and not to open a lid already open`() {
        let time = Samples.now.timeIntervalSince1970
        #expect(LidNotice.sleptTitle == "Put to sleep: the closed Mac got too hot")
        #expect(LidNotice.sleptBody(at: time) == "Slept with the lid closed at \(Format.time(Samples.now)).")
    }

    @Test func `the sleep row lasts 15 minutes from the wake and shows when the sleep began`() {
        let now = Samples.now, woke = now.timeIntervalSince1970 - 5, start = woke - 9 * 3600
        let status = slept(at: start, wokeAt: woke)
        var model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: now)
        #expect(model.recentLidSleep == start && model.statusLine == .lidSlept(start))
        model.now = Date(timeIntervalSince1970: woke + 900)
        #expect(model.recentLidSleep == nil)
    }

    @Test func `without the wake time from an older fan service the 15 minutes count from the sleep`() throws {
        let now = Samples.now, recent = now.timeIntervalSince1970 - 15
        let status = try #require(slept(at: recent, wokeAt: nil)?.v2)
        #expect(LidNotice.sleepToTell(status, told: 0, now: now) == recent)
        #expect(status.lidAwake?.recentSleep(at: now) == recent)
        let old = try #require(slept(at: now.timeIntervalSince1970 - 9 * 3600, wokeAt: nil)?.v2)
        #expect(LidNotice.sleepToTell(old, told: 0, now: now) == nil)
        #expect(old.lidAwake?.recentSleep(at: now) == nil)
    }

    @Test func recoveredShutdownRequestIsNotifiedOnceAtNextLaunch() throws {
        let suite = "lid-shutdown-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let status = Samples.status(Samples.v2(["last_shutdown": ["time": 100.0, "reason": "battery"]]))
        let request = try #require(status?.v2?.lastShutdown)

        #expect(!LidNotice.markShutdownSeen(request, bootedAt: 90, defaults: defaults))
        #expect(!LidNotice.markShutdownSeen(nil, bootedAt: 110, defaults: defaults))
        #expect(LidNotice.markShutdownSeen(request, bootedAt: 110, defaults: defaults))
        let followingLogin = try #require(UserDefaults(suiteName: suite))
        #expect(!LidNotice.markShutdownSeen(request, bootedAt: 120, defaults: followingLogin))
    }
}
