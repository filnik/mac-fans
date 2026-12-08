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
                                 defaults: UserDefaults(suiteName: "order-\(UUID().uuidString)")!, loadStatus: { _, _ in nil })
        let sent = (0..<40).map { "keep-awake \($0 % 2 == 0 ? "on" : "off")" }
        for index in sent.indices { store.actions.setKeepAwake(index % 2 == 0) }
        for _ in 0..<500 where daemon.requests.count < sent.count { try await Task.sleep(for: .milliseconds(20)) }
        #expect(daemon.requests == sent)
    }
}
