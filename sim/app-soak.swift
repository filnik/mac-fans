import Foundation
import Sparkle
@testable import FanMonitor

@MainActor
private final class FixtureMicrophone: CallDetecting {
    var change: ((MicrophoneReading) -> Void)?
    func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) { change = onChange }
    func refresh() {}
}

@main
struct AppSoak {
    @MainActor static func announceAvailability(_ updater: SPUUpdater) {
        updater.willChangeValue(forKey: "canCheckForUpdates")
        updater.didChangeValue(forKey: "canCheckForUpdates")
    }

    @MainActor static func cycleAudioListeners() async {
        let watcher = MicrophoneWatcher()
        watcher.start { _ in }
        _ = await watcher.counts()  // all registrations completed before this watcher goes out of scope
    }

    static func mySampler() -> GuardSampler {
        GuardSampler { buffer, bytes in
            guard let buffer, bytes >= 4 else { return 0 }
            buffer.storeBytes(of: getpid(), as: Int32.self)
            return 1
        }
    }

    static func writeRings(in directory: URL, at t: Double, sequence: Int) throws {
        for (file, magic, size, record) in [
            ("temps-5s", "FT5S", 48, RingBuilder.temp(t)),
            ("temps-1m", "FT1M", 48, RingBuilder.temp(t)),
            ("fans-5s", "FF5S", 48, RingBuilder.bytes(t) + [UInt8](repeating: 0, count: 40)),
            ("fans-1m", "FF1M", 48, RingBuilder.bytes(t) + [UInt8](repeating: 0, count: 40)),
            ("events", "FTEV", 16, RingBuilder.event(t, seq: 1, .profile)),
            ("procs-1m", "FTP1", 400, RingBuilder.proc(t, [("compiler", 4, 1)])),
        ] {
            let url = directory.appendingPathComponent(file + ".ring")
            let index = sequence % 128
            if index == 0 {
                try RingBuilder.file(magic: magic, recordSize: size, capacity: 16, records: []).write(to: url, options: .atomic)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(32 + index % 16 * size))
            try handle.write(contentsOf: Data(record))
            try handle.seek(toOffset: 16)
            try handle.write(contentsOf: Data(RingBuilder.bytes(UInt32((index + 1) % 16)) + RingBuilder.bytes(UInt32(min(16, index + 1)))))
        }
    }

    @MainActor static func main() async throws {
        let ticks = Int(CommandLine.arguments[1])!
        // Require private fixture paths even when the binary is invoked outside the script.
        let env = ProcessInfo.processInfo.environment
        guard let socket = env["FANCURVE_SOCKET"], let db = env["FANCURVE_DB"], let status = env["FANCURVE_STATUS"],
              ![socket, db, status].contains(where: { !$0.hasPrefix("/tmp/") }) else { throw POSIXError(.EINVAL) }
        let directory = URL(fileURLWithPath: db)
        let client = DaemonClient(path: socket)
        let audio = MicrophoneWatcher()
        let suite = "FanMonitor-Soak-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["archived"], forKey: "offeredCrashIDs")
        let offers = CrashOffers(defaults: defaults, historyURL: directory.appending(path: "offers.sqlite"))
        let crash = CrashSummary(process: "fixture", date: .now, exception: "", termination: "", frames: [])
        let incidents = ["archived", "new"].map { CrashIncident(id: $0, summary: crash) }
        offers.load(incidents)
        offers.present(busy: false)
        precondition(offers.showing?.id == "new")
        offers.dismiss()
        offers.load(incidents)
        precondition(!offers.waiting)
        defaults.set("off", forKey: CallSetting.defaultsKey)
        // Never the real SMC: a reading with the fans handed back
        let store = MonitorStore(sample: { _ in Samples.smc(manual: false) }, detector: audio, client: client, defaults: defaults,
                                 handback: { FanHandback.Reading(modes: [0, 0], ftst: 0) })
        let controller = GuardController(defaults: defaults, worker: GuardWorker(makeSampler: mySampler))
        // Keep awake on a fake Mac, and the real backend's observers without an assertion: nothing may be left after each cycle.
        let fakeMac = FakeAwakeBackend(), realMac = KeepAwake.LiveBackend()
        let awake = KeepAwake.Controller(backend: fakeMac, defaults: defaults)
        let sparkle = SparkleController()
        sparkle.start()
        precondition(!sparkle.settings.available)
        let unstarted = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        sparkle.observe(unstarted.updater)
        let microphone = FixtureMicrophone()
        var clock = 0.0, effects: [CallQuiet.Effect] = []
        let calls = CallController(detector: microphone, setting: .always, clock: { clock }, perform: { effects.append($0) })
        calls.start()
        CallNotice.register()
        var sampler = mySampler(), engine = MemoryGuard(uid: getuid(), ownPid: getpid())
        engine.options = .init(stopCommands: true, warnAll: true)
        engine.dryRun = true
        let charts = SeriesCache<HistoryKey, HistorySeries>(), processes = SeriesCache<ProcessKey, ProcessSeries>()
        let start = Date.now
        var peaks: [String: Int] = [:]
        store.setPanelOpen(true)
        for tick in 0..<ticks {
            let time = start.addingTimeInterval(Double(tick * 2))
            if tick % 16 <= 1 {
                let seq = tick / 16, event = ["seq": seq, "type": "manual_off_max_cooling", "time": time.timeIntervalSince1970] as [String: Any]
                let bytes = Samples.json(Samples.v2(["event": event, "updated": time.timeIntervalSince1970, "reason": "emergency"]))
                try bytes.write(to: URL(fileURLWithPath: status), options: .atomic)
                if tick % 16 == 0 { try writeRings(in: directory, at: time.timeIntervalSince1970, sequence: tick / 16) }
            }
            if tick % 64 == 0 { store.setPanelOpen(false); store.setPanelOpen(true) }
            if tick % 512 == 0 { await cycleAudioListeners() }
            if tick % 128 == 0 {
                controller.set(.warnAll, true)
                audio.refresh()
                do {
                    _ = try await DaemonClient(path: socket, limit: .milliseconds(5)).send("late")
                    throw POSIXError(.EPROTO)
                } catch DaemonClient.Failure.lateReply {}
                // Socket ordering also proves the late server-side write completed and the peer closed.
                try await client.command("auto")
                announceAvailability(unstarted.updater)
                controller.set(.warnAll, false)
            }
            if tick % 32 == 0 {
                awake.choose(.h1)
                awake.set(.display(true))
                fakeMac.reading = KeepAwake.Reading(locked: tick % 64 == 0, onBattery: true, percent: tick % 128 == 0 ? 10 : 80)
                fakeMac.send()
                awake.choose(.untilOff)
                awake.shutdown()
                awake.choose(.off)
                precondition(fakeMac.clean)
                realMac.start {}
                realMac.arm(at: Date.now.addingTimeInterval(60))
                realMac.stop()
                realMac.arm(at: nil)
                precondition(realMac.handles.observing == 0 && realMac.handles.assertionsHeld == 0)
            }
            clock = Double(tick)
            if tick % 128 == 0 { microphone.change?(.use(MicrophoneUse(app: "Fixture"))) }
            if tick % 128 == 80 { microphone.change?(.free) }
            calls.tick(available: true)
            for effect in effects {
                if case .send(let command) = effect { try await client.command(command) }
            }
            effects.removeAll(keepingCapacity: true)
            await store.tick(now: time)
            let live = sampler.sample()
            precondition(live.count == 1 && sampler.cachedCount == 1)
            let agent = GuardProcess(pid: 8, ppid: 1, startSeconds: 1, startMicroseconds: 0,
                                     path: "/sample/.codex/packages/codex", uid: getuid(), footprint: 1, startsCommands: false)
            let churn = GuardProcess(pid: Int32(100_000 + tick % 256), ppid: 8, startSeconds: UInt64(tick),
                                     startMicroseconds: 0, path: "/sample/compiler", uid: getuid(), footprint: 1, startsCommands: false)
            func busy(_ offset: Int32, _ parent: Int32, _ path: String) -> GuardProcess {
                GuardProcess(pid: offset + Int32((tick / 8) % 256), ppid: parent, startSeconds: UInt64(tick / 8),
                             startMicroseconds: 0, path: path, uid: getuid(), footprint: 40 * MemoryGuard.gigabyte, startsCommands: false)
            }
            let stopped = busy(200000, 8, "/fixture/tool"), delayed = busy(300000, 8, "/fixture/pending")
            let protected = busy(400000, 8, "/System/fixture"), warning = busy(500000, 1, "/fixture/other")
            let scan = engine.scan(live + [agent, churn, stopped, delayed, protected, warning], now: Double(tick))
            for verdict in scan.verdicts where verdict.process.pid == delayed.pid { engine.postpone(verdict, now: Double(tick)) }
            for (key, value) in engine.cacheSizes {
                peaks[key] = max(peaks[key] ?? 0, value)
                precondition(value <= (key == "samples" ? 36 : 6))
            }
            if tick % 16 == 0 {
                let range = HistoryRange.allCases[(tick / 16) % HistoryRange.allCases.count]
                let rings = store.data.rings
                let h = HistoryKey(range: range, rings: rings, memory: store.history, curve: .standard)
                _ = charts.value(for: h) { HistorySeries.make(range: range, now: time, rings: rings, memory: store.history) }
                _ = processes.value(for: ProcessKey(range: range, rings: rings)) { ProcessSeries.make(range: range, now: time, rings: rings) }
                let row = ProcessEntry(pid: getpid(), uid: getuid(), name: "fixture", watts: 0, cpu: 0, memory: 0, sampled: time.timeIntervalSince1970)
                _ = ProcessDetails.of(row)
            }
            if tick % 128 == 127 {
                // Fence the audio queue and the socket, then sample the harness itself, excluding its driver.
                let counts = await audio.counts()
                _ = try await client.processes()
                let deadline = ContinuousClock.now + .seconds(2)
                while store.refreshing && ContinuousClock.now < deadline { await Task.yield() }
                precondition(!store.refreshing)
                let s = resource_sample_pid(getpid())
                print("sample app \(tick) \(s.rss) \(s.footprint) \(s.fds) \(s.threads) \(s.children)")
                print("cache history=\(store.history.samples.count) guardSampler=\(sampler.cachedCount) details=\(ProcessDetails.cachedCount) audioWatched=\(counts.watched) audioOthers=\(counts.others) rings=\([store.data.rings.temps5s.count, store.data.rings.temps1m.count, store.data.rings.events.count, store.data.rings.procs.count]) guard=\(peaks.sorted { $0.key < $1.key })")
                precondition(sparkle.settings.available)
                precondition(store.history.samples.count <= 302 && store.data.processes != nil && ProcessDetails.cachedCount == 1)
                precondition((1...16).contains(store.data.rings.temps5s.count) && (1...16).contains(store.data.rings.procs.count))
            }
        }
        print("app completed \(ticks) ticks")
    }
}
