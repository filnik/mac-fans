import Foundation
@testable import FanMonitor

/// A Mac that takes no real assertion: tests, previews and the soak use it for Keep awake.
@MainActor
final class FakeAwakeBackend: KeepAwake.Backend {
    var hasBattery = true
    var reading = KeepAwake.Reading()
    private(set) var observing = false
    private(set) var starts = 0
    private(set) var held = (system: false, display: false)
    private(set) var armed: Date?
    /// How many times an assertion was taken, by each kind.
    private(set) var taken = (system: 0, display: 0)
    private var changed: (@MainActor () -> Void)?

    func read() -> KeepAwake.Reading { reading }

    func start(changed: @escaping @MainActor () -> Void) {
        observing = true
        starts += 1
        self.changed = changed
    }

    func stop() {
        observing = false
        changed = nil
    }

    func hold(system: Bool, display: Bool) {
        if system, !held.system { taken.system += 1 }
        if display, !held.display { taken.display += 1 }
        held = (system, display)
    }

    func arm(at date: Date?) { armed = date }

    /// Nothing observed, held or timed.
    var clean: Bool { !observing && !held.system && !held.display && armed == nil }

    /// The event the Mac would report.
    func send() { changed?() }
}
