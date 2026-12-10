import Foundation
import Testing
@testable import FanMonitor

/// (8 Dec) Commands reach fancurve in the order the app sent them: `quiet off` then `quiet 150` in one step must not swap.
@MainActor
struct CommandOrderTests {
    private final class Silent: CallDetecting {
        func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) {}
        func refresh() {}
    }

    @Test func `commands sent one after the other arrive in that order`() async throws {
        let daemon = try FakeDaemon { _ in "ok" }
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: Silent(), client: DaemonClient(path: daemon.path),
                                 defaults: UserDefaults(suiteName: "order-\(UUID().uuidString)")!, loadStatus: { _, _ in nil },
                                 handback: { .init(modes: [0, 0], ftst: 0) })
        let sent = (0..<40).map { "keep-awake \($0 % 2 == 0 ? "on" : "off")" }
        for index in sent.indices { store.actions.setKeepAwake(index % 2 == 0) }
        for _ in 0..<500 where daemon.requests.count < sent.count { try await Task.sleep(for: .milliseconds(20)) }
        #expect(daemon.requests == sent)
    }

    @Test func `a queue past its limit against a stalled fancurve drops the oldest and keeps the order`() async throws {
        let stalled = DispatchSemaphore(value: 0)
        let daemon = try FakeDaemon { request in
            if request == "manual 0 0" { stalled.wait() }
            return "ok"
        }
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: Silent(), client: DaemonClient(path: daemon.path),
                                 defaults: UserDefaults(suiteName: "order-\(UUID().uuidString)")!, loadStatus: { _, _ in nil },
                                 handback: { .init(modes: [0, 0], ftst: 0) })
        store.actions.setManual(0, .choice(.untilSwitchBack))
        for _ in 0..<500 where daemon.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(daemon.requests == ["manual 0 0"])
        // 100 more while the first one waits for its reply: the newest `outboxLimit` stay, the rest are dropped.
        for percent in 1...100 { store.actions.setManual(percent, .choice(.untilSwitchBack)) }
        stalled.signal()
        let kept = (101 - MonitorStore.outboxLimit...100).map { "manual \($0) 0" }
        for _ in 0..<500 where daemon.requests.count < 1 + kept.count { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(daemon.requests == ["manual 0 0"] + kept)
    }
}
