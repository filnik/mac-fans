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

    @Test func recoveredShutdownRequestIsNotifiedOnceAtNextLaunch() throws {
        let suite = "lid-shutdown-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let status = Samples.status(Samples.v2(["last_shutdown": ["time": 100.0, "reason": "battery"]]))
        let request = try #require(status?.v2?.lastShutdown)

        #expect(!LidNotice.markShutdownSeen(request, launchedAt: 90, defaults: defaults))
        #expect(!LidNotice.markShutdownSeen(nil, launchedAt: 110, defaults: defaults))
        #expect(LidNotice.markShutdownSeen(request, launchedAt: 110, defaults: defaults))
        let followingLogin = try #require(UserDefaults(suiteName: suite))
        #expect(!LidNotice.markShutdownSeen(request, launchedAt: 120, defaults: followingLogin))
    }
}
