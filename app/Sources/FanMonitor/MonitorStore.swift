import Foundation
import Observation

/// Samples the SMC and fancurve's status file: every second with the panel open, every 5 s with it closed.
/// With the panel open it also asks fancurve for the processes and re-reads the ring files.
@MainActor
@Observable
final class MonitorStore {
    private(set) var model = PanelModel.empty
    private(set) var history = History()
    private(set) var data = PanelData()
    private(set) var sheet: QuitSheet?
    /// A command fancurve refused, for the footer.
    private(set) var notice: String?
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let reader = SMCReader.shared
    @ObservationIgnored private let client = DaemonClient()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var panelOpen = false
    @ObservationIgnored private var smc = SMCSample()
    @ObservationIgnored private var lastSample = Date.distantPast
    @ObservationIgnored private var curve = Curve.standard
    @ObservationIgnored private var notifier = EventNotifier(
        notified: UserDefaults.standard.object(forKey: EventNotifier.defaultsKey) as? Int)
    @ObservationIgnored private var manualEnded: Date?
    @ObservationIgnored private var lastDuration = ManualDuration.untilSwitchBack
    @ObservationIgnored private var status: FancurveStatus?
    @ObservationIgnored private var processesAt = Date.distantPast
    /// One `procs` at a time, so a slow reply is never overwritten by an older one or piled up.
    @ObservationIgnored private var processesTask: Task<Void, Never>?
    @ObservationIgnored private var shortRingsAt = Date.distantPast
    @ObservationIgnored private var longRingsAt = Date.distantPast
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    var actions: PanelActions {
        PanelActions(
            setProfile: { [weak self] source, profile in self?.send(DaemonClient.profile(source, profile)) },
            setManual: { [weak self] percent, timer in
                if case .choice(let duration) = timer { self?.lastDuration = duration }
                self?.send(DaemonClient.manual(percent: percent, timer: timer))
            },
            backToProfile: { [weak self] in self?.send(DaemonClient.auto) },
            setKeepAwake: { [weak self] on in self?.send(DaemonClient.keepAwake(on)) },
            askQuit: { [weak self] process, kind in self?.ask(process, kind) },
            answer: { [weak self] sheet, action in self?.answer(sheet, action) })
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                let open = self.panelOpen
                try? await Task.sleep(for: .seconds(open ? 1 : 5), tolerance: .seconds(open ? 0.1 : 1))
            }
        }
    }

    func setPanelOpen(_ open: Bool) {
        guard open != panelOpen else { return }
        panelOpen = open
        start()
    }

    private func tick() async {
        let now = Date.now
        let status = FancurveStatus.load(now: now)
        self.status = status
        if let curve = status?.curve { self.curve = curve }
        notify(status)
        // With the panel open the SMC is read every other second: the ticks in between only move the countdown.
        if now.timeIntervalSince(lastSample) >= (panelOpen ? 1.9 : 0) {
            // With the panel closed and fancurve reporting its reading, the 138 sensors can stay unread.
            let needsSensors = panelOpen || status == nil || status?.warming == true || status?.reading == nil
            var sample = await reader.sample(sensors: needsSensors)
            guard !Task.isCancelled else { return }
            if !needsSensors { sample.sensors = smc.sensors }
            smc = sample
            lastSample = now
            history.append(HistorySample(
                time: now, average: status.flatMap { $0.warming ? nil : $0.average },
                reading: status?.reading ?? (needsSensors ? sample.hottest?.value : nil),
                fans: sample.fans.map(\.current), level: status.map { ($0.curve ?? curve).clamped($0.level) }))
        }
        if panelOpen { refreshData(now) }
        publish(now)
    }

    private func publish(_ now: Date) {
        if status?.isSafetyMaximum != true { manualEnded = nil }
        model = PanelModel.make(
            status: status, smc: smc, fallbackCurve: curve, now: now, manualEnded: manualEnded, lastDuration: lastDuration)
        onChange?()
    }

    /// The "Max cooling on" notification, once per event.
    private func notify(_ status: FancurveStatus?) {
        guard let v2 = status?.v2, let time = notifier.manualEnded(by: v2.event, ring: { RingFile.events() }) else { return }
        UserDefaults.standard.set(notifier.notified, forKey: EventNotifier.defaultsKey)
        manualEnded = Date(timeIntervalSince1970: time)
        MaxCoolingNotice.post(profile: v2.profile)
    }

    /// Off the main thread: the processes every 2 s, the short rings every 10 s, the week-long ones every minute.
    private func refreshData(_ now: Date) {
        if now.timeIntervalSince(processesAt) >= 2, processesTask == nil {
            processesAt = now
            processesTask = Task { [client] in
                data.processes = try? await client.processes()
                processesTask = nil
            }
        }
        if now.timeIntervalSince(shortRingsAt) >= 10 {
            shortRingsAt = now
            Task {
                let (temps, events) = await Task.detached { (RingFile.temps5s(), RingFile.events()) }.value
                (data.rings.temps5s, data.rings.events) = (temps, events)
            }
        }
        if now.timeIntervalSince(longRingsAt) >= 60 {
            longRingsAt = now
            Task {
                let (temps, procs) = await Task.detached { (RingFile.temps1m(), RingFile.procs()) }.value
                (data.rings.temps1m, data.rings.procs) = (temps, procs)
            }
        }
    }

    /// Sends a command, then reads the status again until fancurve has written a new one (it applies the command in its
    /// next cycle, up to about a second later), for 3 s at most.
    private func send(_ request: String) {
        Task { [client] in
            do {
                let before = status?.updated
                try await client.command(request)
                let deadline = ContinuousClock.now + Self.confirmLimit
                repeat {
                    try? await Task.sleep(for: .milliseconds(300))
                    status = FancurveStatus.load(now: .now)
                    publish(.now)
                } while status?.updated == before && ContinuousClock.now < deadline
            } catch {
                show(error)
            }
        }
    }

    static let confirmLimit: Duration = .seconds(3)

    private func show(_ error: any Error) {
        notice = DaemonClient.notice(for: error, emergencyOn: curve.emergencyOn)
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { notice = nil }
        }
    }

    /// Opens the confirmation for a process that is still the one the list shows.
    private func ask(_ process: ProcessEntry, _ kind: QuitSheet.Kind) {
        guard let identity = ProcessIdentity.capture(of: process) else {
            processesAt = .distantPast
            return
        }
        sheet = QuitSheet(kind: kind, process: process, identity: identity)
    }

    private func answer(_ sheet: QuitSheet, _ action: QuitSheet.Action) {
        self.sheet = nil
        guard action != .cancel, let identity = sheet.identity else { return }
        let process = sheet.process
        ProcessQuit.quit(process, identity: identity, force: action == .forceQuit)
        processesAt = .distantPast
        guard action == .quit else { return }
        Task {
            try? await Task.sleep(for: ProcessQuit.grace)
            if ProcessQuit.isAlive(identity, pid: process.pid), self.sheet == nil {
                self.sheet = QuitSheet(kind: .stuck, process: process, identity: identity)
            }
        }
    }
}
