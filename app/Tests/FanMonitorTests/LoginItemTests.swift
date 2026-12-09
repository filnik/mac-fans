import AppKit
import ServiceManagement
import Testing
@testable import FanMonitor

/// Open at login against a fake macOS: the real SMAppService is never called.
@MainActor
struct LoginItemTests {
    final class FakeSystem: LoginItemSystem, @unchecked Sendable {
        struct State {
            var status: SMAppService.Status
            var registers = 0
            var unregisters = 0
            var fails = false
            var bare = false
            var readsStarted = 0
            var held: DispatchSemaphore?
        }

        private let lock = NSLock()
        private var current: State
        init(_ status: SMAppService.Status) { current = State(status: status) }

        private func withLock<T>(_ body: (inout State) throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body(&current)
        }

        var registers: Int { withLock { $0.registers } }
        var unregisters: Int { withLock { $0.unregisters } }
        var readsStarted: Int { withLock { $0.readsStarted } }
        func set(_ status: SMAppService.Status) { withLock { $0.status = status } }
        func failing(_ fails: Bool = true) { withLock { $0.fails = fails } }
        func bare() { withLock { $0.bare = true } }
        /// The next read takes the status now and returns it once the semaphore is signalled.
        func holdNextRead() -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            withLock { $0.held = gate }
            return gate
        }

        func status() -> LoginItemStatus {
            let (status, gate) = withLock { state -> (LoginItemStatus, DispatchSemaphore?) in
                state.readsStarted += 1
                defer { state.held = nil }
                return (state.bare ? .unavailable : LoginItemStatus.make(state.status), state.held)
            }
            gate?.wait()
            return status
        }
        func register() throws {
            try withLock {
                $0.registers += 1
                if $0.fails { throw CocoaError(.featureUnsupported) }
                $0.status = .enabled
            }
        }
        func unregister() throws {
            try withLock {
                $0.unregisters += 1
                if $0.fails { throw CocoaError(.featureUnsupported) }
                $0.status = .notRegistered
            }
        }
    }

    private func defaults() -> UserDefaults {
        let name = "LoginItemTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func `macOS statuses map to the switch and only enabled reads on`() {
        #expect(LoginItemStatus.make(.enabled) == .on)
        #expect(LoginItemStatus.make(.notRegistered) == .off)
        #expect(LoginItemStatus.make(.requiresApproval) == .needsApproval)
        #expect(LoginItemStatus.make(.notFound) == .off)
    }

    @Test func `a bare binary is unavailable and never asks macOS to register`() throws {
        let bare = MainAppLoginItem(isApp: false)
        #expect(bare.status() == .unavailable)
        try bare.register()
        try bare.unregister()
    }

    @Test func `a tap before the first read does nothing`() async {
        let system = FakeSystem(.notRegistered)
        let controller = LoginItemController(system: system, defaults: defaults(), inApplications: true)
        #expect(controller.status == .unavailable)
        await controller.set(true)
        #expect(system.registers == 0)
    }

    @Test func `the first launch registers once and remembers it`() async {
        let system = FakeSystem(.notRegistered), defaults = defaults()
        let controller = LoginItemController(system: system, defaults: defaults, inApplications: true)
        await controller.applyDefaultOnce(allowed: true)
        #expect(system.registers == 1)
        #expect(controller.status == .on)
        #expect(defaults.bool(forKey: LoginItemDefault.appliedKey))
        await LoginItemController(system: system, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(system.registers == 1)
    }

    @Test func `turned off in the app or in System Settings it stays off at the next launches`() async {
        let system = FakeSystem(.notRegistered), defaults = defaults()
        let controller = LoginItemController(system: system, defaults: defaults, inApplications: true)
        await controller.applyDefaultOnce(allowed: true)
        await controller.set(false)
        #expect(system.unregisters == 1)
        #expect(controller.status == .off)
        await LoginItemController(system: system, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(system.registers == 1)
        // On again by hand, then off in System Settings.
        await controller.set(true)
        system.set(.notRegistered)
        let next = LoginItemController(system: system, defaults: defaults, inApplications: true)
        await next.applyDefaultOnce(allowed: true)
        #expect(system.registers == 2)
        #expect(next.status == .off)
    }

    @Test func `already registered is only remembered and a copy that may not register waits`() async {
        let enabled = FakeSystem(.enabled), defaults = defaults()
        await LoginItemController(system: enabled, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(enabled.registers == 0)
        #expect(defaults.bool(forKey: LoginItemDefault.appliedKey))

        let off = FakeSystem(.notRegistered), other = self.defaults()
        await LoginItemController(system: off, defaults: other, inApplications: true).applyDefaultOnce(allowed: false)
        #expect(off.registers == 0)
        #expect(!other.bool(forKey: LoginItemDefault.appliedKey))

        let bare = FakeSystem(.notRegistered)
        bare.bare()
        await LoginItemController(system: bare, defaults: other, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(bare.registers == 0)
        #expect(!other.bool(forKey: LoginItemDefault.appliedKey))
    }

    @Test func `a failed register snaps the switch back to what macOS has`() async {
        let system = FakeSystem(.notRegistered)
        system.failing()
        let controller = LoginItemController(system: system, defaults: defaults(), inApplications: true)
        await controller.refresh()
        await controller.set(true)
        #expect(system.registers == 1)
        #expect(controller.status == .off)
    }

    @Test func `the switch reads System Settings again and does nothing in a build that can't open at login`() async {
        let system = FakeSystem(.enabled)
        let controller = LoginItemController(system: system, defaults: defaults(), inApplications: true)
        await controller.refresh()
        #expect(controller.status == .on)
        system.set(.requiresApproval)
        await controller.refresh()
        #expect(controller.status == .needsApproval)
        system.bare()
        await controller.refresh()
        await controller.set(true)
        #expect(system.registers == 0)
        #expect(controller.status == .unavailable)
    }

    @Test func `Remove unregisters the login item and leaves one that is off alone`() async {
        let system = FakeSystem(.enabled), removed = defaults()
        await LoginItemController(system: system, defaults: removed, inApplications: true).serviceRemoved()
        #expect(system.unregisters == 1)
        #expect(removed.bool(forKey: LoginItemDefault.appliedKey))
        #expect(system.status() == .off)

        let waiting = FakeSystem(.requiresApproval)
        await LoginItemController(system: waiting, defaults: defaults(), inApplications: true).serviceRemoved()
        #expect(waiting.unregisters == 1)

        let off = FakeSystem(.notRegistered)
        await LoginItemController(system: off, defaults: defaults(), inApplications: true).serviceRemoved()
        #expect(off.unregisters == 0)
    }

    @Test func `after Remove the default never registers and Remove during the pause settles it`() async {
        let updated = FakeSystem(.notRegistered), defaults = defaults()
        defaults.set(true, forKey: FirstLaunchInstall.removedKey)
        await LoginItemController(system: updated, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(updated.registers == 0)

        let fresh = FakeSystem(.notRegistered), other = self.defaults()
        let controller = LoginItemController(system: fresh, defaults: other, inApplications: true)
        await controller.serviceRemoved()
        await controller.applyDefaultOnce(allowed: true)
        #expect(fresh.registers == 0)
        #expect(other.bool(forKey: LoginItemDefault.appliedKey))
    }

    @Test func `a failed default register is tried again at the next launch`() async {
        let system = FakeSystem(.notRegistered), defaults = defaults()
        system.failing()
        await LoginItemController(system: system, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(system.registers == 1)
        #expect(!defaults.bool(forKey: LoginItemDefault.appliedKey))
        system.failing(false)
        await LoginItemController(system: system, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true)
        #expect(system.registers == 2)
        #expect(defaults.bool(forKey: LoginItemDefault.appliedKey))
    }

    @Test func `a copy outside Applications shows the switch disabled and never registers`() async {
        let system = FakeSystem(.notRegistered)
        let controller = LoginItemController(system: system, defaults: defaults(), inApplications: false)
        await controller.refresh()
        #expect(controller.status == .notInApplications)
        #expect(!controller.status.changeable)
        await controller.set(true)
        await controller.toggle()
        #expect(system.registers == 0)
    }

    @Test func `a choice made before the default settles it`() async {
        let system = FakeSystem(.notRegistered), defaults = defaults()
        let controller = LoginItemController(system: system, defaults: defaults, inApplications: true)
        await controller.refresh()
        await controller.set(false)
        await controller.applyDefaultOnce(allowed: true)
        #expect(system.registers == 0)
        #expect(controller.status == .off)
    }

    @Test func `a launch as a login item settles the default without registering`() async {
        let system = FakeSystem(.notRegistered), defaults = defaults()
        await LoginItemController(system: system, defaults: defaults, inApplications: true).applyDefaultOnce(allowed: true, atLogin: true)
        #expect(system.registers == 0)
        #expect(defaults.bool(forKey: LoginItemDefault.appliedKey))
    }

    @Test func `the open event tells a login item launch apart`() {
        func open(_ data: NSAppleEventDescriptor?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication), targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            if let data { event.setParam(data, forKeyword: AEKeyword(keyAEPropData)) }
            return event
        }
        #expect(LoginItemDefault.launchedAsLoginItem(open(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)))))
        #expect(!LoginItemDefault.launchedAsLoginItem(open(nil)))
        #expect(!LoginItemDefault.launchedAsLoginItem(open(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsServiceItem)))))
        #expect(!LoginItemDefault.launchedAsLoginItem(nil))
    }

    @Test func `a reopen right after launch leaves the panel closed`() {
        #expect(!SingleInstance.reopenShowsPanel(since: .seconds(3)))
        #expect(SingleInstance.reopenShowsPanel(since: .seconds(10)))
    }

    @Test func `a tap while waiting for approval unregisters`() async {
        let system = FakeSystem(.requiresApproval)
        let controller = LoginItemController(system: system, defaults: defaults(), inApplications: true)
        await controller.refresh()
        await controller.toggle()
        #expect(system.registers == 0)
        #expect(system.unregisters == 1)
        #expect(controller.status == .off)
    }

    @Test func `a read that started before a register never lands after it`() async throws {
        let system = FakeSystem(.notRegistered)
        let controller = LoginItemController(system: system, defaults: defaults(), inApplications: true)
        await controller.refresh()
        let gate = system.holdNextRead()
        let reading = Task { await controller.refresh() }
        while system.readsStarted < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let switching = Task { await controller.set(true) }
        try await Task.sleep(for: .milliseconds(200))
        gate.signal()
        await reading.value
        await switching.value
        #expect(controller.status == .on)
    }

    @Test func `the default waits the pause and then while the service is at work`() async {
        var naps: [Duration] = []
        var busy = 2
        await LoginItemDefault.settle(busy: { defer { busy -= 1 }; return busy > 0 }, sleep: { naps.append($0) })
        #expect(naps == [LoginItemDefault.pause, .seconds(1), .seconds(1)])

        naps = []
        await LoginItemDefault.settle(busy: { true }, sleep: { naps.append($0) })
        #expect(naps.count == 1 + LoginItemDefault.busyLimit)
    }
}
