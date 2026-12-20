import Foundation
import CoreAudio
import Testing
@testable import FanMonitor

private final class WeakReference<T: AnyObject> {
    weak var value: T?
    init(_ value: T?) { self.value = value }
}

private final class Registrations: @unchecked Sendable {
    let lock = NSLock()
    var count = 0
    func change(_ by: Int) -> OSStatus { lock.withLock { count += by }; return noErr }
    var outstanding: Int { lock.withLock { count } }
}

private actor WaitingRings: MonitorRings {
    func power(in directory: URL) async -> PowerHistoryLoad { .ready([]) }
    var shortReads = 0, longReads = 0
    var pending: [CheckedContinuation<Void, Never>] = []
    func short(in directory: URL) async -> (temps: [TempRecord]?, events: [EventRecord]?) {
        shortReads += 1
        await withCheckedContinuation { pending.append($0) }
        return (nil, nil)
    }
    func long(in directory: URL) async -> (temps: [TempRecord]?, procs: [ProcRecord]?) {
        longReads += 1
        await withCheckedContinuation { pending.append($0) }
        return (nil, nil)
    }
    func release() { for continuation in pending { continuation.resume() }; pending = [] }
}

/// The listener Core Audio would call, and the queue it would call it on.
private final class AudioNotices: @unchecked Sendable {
    private let lock = NSLock()
    private var target: (queue: DispatchQueue, listener: AudioObjectPropertyListenerBlock)?

    func keep(_ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) {
        lock.withLock { target = (queue, listener) }
    }

    func fire() {
        guard let target = lock.withLock({ target }) else { return }
        nonisolated(unsafe) let listener = target.listener
        target.queue.async {
            var address = AudioObjectPropertyAddress()
            listener(1, &address)
        }
    }
}

@MainActor
final class SilentDetector: CallDetecting {
    func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) {}
    func refresh() {}
}

@MainActor
struct ResourceLifetimeTests {
    /// The deadline only bounds a hang: a loaded CI runner took 2.7 s for what takes milliseconds here.
    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline, "timed out waiting for fixture")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func removingAHALListenerReleasesItsCapture() async throws {
        let api = MicrophoneListeners()
        let queue = DispatchQueue(label: "test.audio.listener")
        func registerThenRemove(_ token: Registrations) throws {
            let id = AudioObjectID(kAudioObjectSystemObject)
            let address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let listener: AudioObjectPropertyListenerBlock = { _, _ in _ = token.change(1) }
            let remove = try #require(api.install(id, address, queue, listener))
            remove()
        }
        var token: Registrations? = Registrations()
        let probe = WeakReference(token)
        try registerThenRemove(token!)
        token = nil
        try await waitUntil { probe.value == nil }
    }

    @Test func microphoneRegistrationsEndWithWatcher() async throws {
        let registrations = Registrations()
        var watcher: MicrophoneWatcher? = MicrophoneWatcher(listeners: .init(
            install: { _, _, _, _ in
                _ = registrations.change(1)
                return { _ = registrations.change(-1) }
            }))
        let ready = Registrations()
        watcher?.start { _ in _ = ready.change(1) }
        try await waitUntil { ready.outstanding > 0 }
        #expect(registrations.outstanding >= 2)
        watcher = nil
        try await waitUntil { registrations.outstanding == 0 }
    }

    @Test func slowAudioRefreshCoalesces() async throws {
        let gate = DispatchSemaphore(value: 0), reads = Registrations()
        let watcher = MicrophoneWatcher(listeners: .init(install: { _, _, _, _ in {} },
                                                        processes: { _ in
            _ = reads.change(1)
            if reads.outstanding == 1 { _ = gate.wait(timeout: .now() + 20) }
            return []
        }))
        watcher.start { _ in }
        try await waitUntil { reads.outstanding > 0 }
        // The first read stays held until the whole burst is in (20 s only bounds a hang): the order decides, not the clock.
        for _ in 0..<100 { watcher.refresh() }
        gate.signal()
        try await waitUntil { reads.outstanding >= 2 }
        _ = await watcher.counts()
        #expect(reads.outstanding == 2)
    }

    @Test func `a burst of audio notices during a slow read coalesces into one more read`() async throws {
        let gate = DispatchSemaphore(value: 0), reads = Registrations(), notices = AudioNotices()
        let watcher = MicrophoneWatcher(listeners: .init(
            install: { _, address, queue, listener in
                if address.mSelector == kAudioHardwarePropertyProcessObjectList { notices.keep(queue, listener) }
                return {}
            },
            processes: { _ in
                _ = reads.change(1)
                if reads.outstanding == 1 { _ = gate.wait(timeout: .now() + 20) }
                return []
            }))
        watcher.start { _ in }
        try await waitUntil { reads.outstanding > 0 }
        // Core Audio calls the listener on the watcher's queue: twelve notices wait behind the read, which stays held
        // (20 s only bounds a hang) until every one is queued.
        for _ in 0..<12 { notices.fire() }
        gate.signal()
        try await waitUntil { reads.outstanding >= 2 }
        _ = await watcher.counts()
        #expect(reads.outstanding == 2)
    }

    @Test func panelChangesDuringOneReadCoalesce() async throws {
        let samples = WaitingRings()
        let store = MonitorStore(sample: { _ in _ = await samples.short(in: URL(fileURLWithPath: "/")); return SMCSample() },
                                 detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
                                 loadStatus: { _, _ in nil }, handback: { .init(modes: [0, 0], ftst: 0) })
        store.start()
        try await waitUntil { await samples.shortReads > 0 }
        for i in 0..<40 {
            store.setPanelOpen(i.isMultiple(of: 2))
            try await Task.sleep(for: .milliseconds(1))
        }
        let count = await samples.shortReads
        await samples.release()
        #expect(count == 1)
    }

    @Test func guardWorkerEndsWithOwner() async throws {
        var worker: GuardWorker? = GuardWorker(makeSampler: { GuardSampler(listPids: { _, _ in 0 }) })
        let observed = WeakReference(worker)
        await worker?.apply(GuardSettings(warnAll: true), revision: 1)
        try await Task.sleep(for: .milliseconds(50))
        worker = nil
        try await waitUntil { observed.value == nil }
        await observed.value?.apply(GuardSettings(), revision: 2)
    }

    @Test func approvalPollingEndsWithController() async throws {
        var controller: ServiceController? = ServiceController()
        var token: Registrations? = Registrations()
        let probe = WeakReference(token)
        controller?.watchApproval { [token] in _ = token?.change(1) }
        try await waitUntil { (probe.value?.outstanding ?? 0) > 0 }
        controller = nil
        token = nil
        try await waitUntil { probe.value == nil }
    }

    @Test func sleepingMonitorReleasesStore() async throws {
        var store: MonitorStore? = MonitorStore(sample: { _ in SMCSample() }, detector: SilentDetector(),
                                                loadStatus: { _, _ in nil }, handback: { .init(modes: [0, 0], ftst: 0) })
        let observed = WeakReference(store)
        store?.start()
        try await waitUntil { store?.history.samples.isEmpty == false }
        store = nil
        try await waitUntil { observed.value == nil }
    }

    @Test func slowRingReadsCoalesce() async throws {
        let rings = WaitingRings()
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: SilentDetector(), rings: rings,
                                 client: DaemonClient(path: "/dev/null"), loadStatus: { _, _ in nil }, handback: { .init(modes: [0, 0], ftst: 0) })
        store.setPanelOpen(true)
        for i in 1...40 {
            await store.tick(now: Date.now.addingTimeInterval(Double(i * 61)))
        }
        // Both reads start whatever the speed; the pause gives a second read, if coalescing broke, time to show.
        try await waitUntil { await rings.shortReads >= 1 }
        try await waitUntil { await rings.longReads >= 1 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await rings.shortReads == 1)
        #expect(await rings.longReads == 1)
        await rings.release()
    }
}
