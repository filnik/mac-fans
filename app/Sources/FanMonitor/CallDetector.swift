import CAudioListener
import CoreAudio
import Foundation

/// How the microphone is watched: by client process where Core Audio lists them (macOS 14.2), else by the input
/// device, which cannot tell a call from any other recording.
struct CallDetection: Sendable, Equatable {
    enum Client: Sendable, Equatable { case call(String), other, unknown }

    private(set) var byProcess = false

    /// `listed`: Core Audio gave the list of its client processes just now, even an empty one. Asked at every read:
    /// a list that fails once no longer leaves the whole session on the device.
    mutating func update(listed: Bool) {
        if listed { byProcess = true }
    }

    /// A bundle identifier that could not be read is asked again at the next read.
    static func client(bundle: String?) -> Client {
        guard let bundle else { return .unknown }
        return CallApps.name(forBundle: bundle).map(Client.call) ?? .other
    }
}

/// Tells when a browser or a call app records, from what Core Audio says about its client processes. It only reads
/// properties: it never opens the microphone, so macOS asks for no permission and shows no orange dot.
@MainActor
final class MicrophoneWatcher: CallDetecting {
    private let core: MicrophoneWatcherCore

    init(listeners: MicrophoneListeners = MicrophoneListeners()) {
        core = MicrophoneWatcherCore(listeners: listeners)
    }

    func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) {
        core.start { reading in Task { @MainActor in onChange(reading) } }
    }

    func refresh() { core.refresh() }
    func counts() async -> (watched: Int, others: Int) { await core.counts() }
}

/// Use the same HAL entry points for the system, input device and per-process listeners.
struct MicrophoneListeners: Sendable {
    typealias Cancellation = () -> Void
    var install: @Sendable (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, @escaping AudioObjectPropertyListenerBlock) -> Cancellation? = {
        FMObserveAudioProperty($0, $1, $2, $3)
    }
    var processes: @Sendable (AudioObjectID) -> [AudioObjectID]? = MicrophoneWatcherCore.processes
    /// A client process's bundle identifier, and a property that is 0 or 1: nil when Core Audio does not answer.
    var bundle: @Sendable (AudioObjectID) -> String? = MicrophoneWatcherCore.bundle
    var flag: @Sendable (AudioObjectID, AudioObjectPropertySelector) -> Bool? = MicrophoneWatcherCore.flag
}

/// Everything here runs on `queue`. Core Audio announces a new or gone client process and any change of a process
/// (it started or stopped I/O, its devices changed), not `IsRunningInput` itself: each announcement reads it again.
private final class MicrophoneWatcherCore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.neednerd.fanmonitor.calls", qos: .utility)
    private let listeners: MicrophoneListeners
    private let refreshSignal: DispatchSourceUserDataOr

    init(listeners: MicrophoneListeners) {
        self.listeners = listeners
        refreshSignal = DispatchSource.makeUserDataOrSource(queue: queue)
        refreshSignal.setEventHandler { [weak self] in
            guard let self, report != nil else { return }
            read()
        }
        refreshSignal.activate()
    }

    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var report: (@Sendable (MicrophoneReading) -> Void)?
    private var systemListeners: [MicrophoneListeners.Cancellation] = []
    /// The client processes that are a browser or a call app, each with its listener.
    private var watched: [AudioObjectID: (name: String, remove: MicrophoneListeners.Cancellation)] = [:]
    /// The other client processes, so their bundle identifier is asked once.
    private var others: Set<AudioObjectID> = []
    /// macOS 14.0 and 14.1 have no process objects: the default input device, and whether anybody runs it.
    private var device: (id: AudioObjectID, remove: MicrophoneListeners.Cancellation)?
    private var detection = CallDetection()
    /// The last read missed something: the list of clients, who one of them is, or the listener on a call app or the device.
    private var blind = false
    private var last: MicrophoneReading?

    func start(report: @escaping @Sendable (MicrophoneReading) -> Void) {
        queue.async { [self] in
            guard self.report == nil else { return }
            self.report = report
            // Both, whichever way it is watched now: the list of processes is what moves it off the device.
            for selector in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDefaultInputDevice] {
                // Through the coalescing signal: a burst of notices behind a slow read is one read, not one each.
                let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
                if let remove = listeners.install(system, Self.address(selector), queue, listener) { systemListeners.append(remove) }
            }
            read()
        }
    }

    deinit {
        refreshSignal.cancel()
        for remove in systemListeners { remove() }
        followProcesses([])
        unfollowDevice()
    }

    func refresh() {
        refreshSignal.or(data: 1)
    }

    func counts() async -> (Int, Int) {
        await withCheckedContinuation { result in
            queue.async { [self] in result.resume(returning: (watched.count, others.count)) }
        }
    }

    private func read() {
        let processes = listeners.processes(system)
        detection.update(listed: processes != nil)
        if detection.byProcess {
            unfollowDevice()
            // A read that failed keeps what was being watched.
            blind = processes.map { !followProcesses(Set($0)) } ?? true
        } else {
            blind = !followDevice()
        }
        publish()
    }

    private func publish() {
        let reading = current()
        guard last != reading else { return }
        last = reading
        report?(reading)
    }

    /// A call that is seen is a call. Without one, a read that failed is `unknown`: never "nobody at the microphone".
    private func current() -> MicrophoneReading {
        var unknown = blind
        if detection.byProcess {
            var recording: [AudioObjectID] = []
            for id in watched.keys {
                switch listeners.flag(id, kAudioProcessPropertyIsRunningInput) {
                case true?: recording.append(id)
                case false?: break
                case nil: unknown = true
                }
            }
            if let name = recording.min().flatMap({ watched[$0]?.name }) { return .use(MicrophoneUse(app: name)) }
        } else if let device {
            switch listeners.flag(device.id, kAudioDevicePropertyDeviceIsRunningSomewhere) {
            case true?: return .use(MicrophoneUse(app: nil))
            case false?: break
            case nil: unknown = true
            }
        }
        return unknown ? .unknown : .free
    }

    /// False when a client could not be identified or a call app's could not be listened to: both are asked again at the next read.
    private func followProcesses(_ present: Set<AudioObjectID>) -> Bool {
        var complete = true
        let any = Self.address(kAudioObjectPropertySelectorWildcard, scope: kAudioObjectPropertyScopeWildcard, element: kAudioObjectPropertyElementWildcard)
        for (id, entry) in watched where !present.contains(id) {
            entry.remove()
            watched[id] = nil
        }
        others.formIntersection(present)
        for id in present where watched[id] == nil && !others.contains(id) {
            switch CallDetection.client(bundle: listeners.bundle(id)) {
            case .unknown: complete = false
            case .other: others.insert(id)
            case .call(let name):
                let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.publish() }
                if let remove = listeners.install(id, any, queue, listener) { watched[id] = (name, remove) } else { complete = false }
            }
        }
        return complete
    }

    /// False when the default input device could not be read or listened to. A Mac without one has nothing to miss.
    private func followDevice() -> Bool {
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var which = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        let read = AudioObjectGetPropertyData(system, &which, 0, nil, &size, &id) == noErr
        if !read { id = AudioObjectID(kAudioObjectUnknown) }
        guard id != device?.id else { return read }
        let running = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        unfollowDevice()
        guard id != kAudioObjectUnknown else { return read }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.publish() }
        guard let remove = listeners.install(id, running, queue, listener) else { return false }
        device = (id, remove)
        return true
    }

    private func unfollowDevice() {
        guard let device else { return }
        device.remove()
        self.device = nil
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// Core Audio's client processes; nil when it has no such list (macOS 14.0 and 14.1) or the read failed.
    fileprivate static func processes(_ system: AudioObjectID) -> [AudioObjectID]? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &list) == noErr else { return nil }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    fileprivate static func flag(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool? {
        var address = address(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    fileprivate static func bundle(_ id: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
