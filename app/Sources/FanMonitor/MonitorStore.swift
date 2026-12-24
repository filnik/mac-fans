import Foundation
import Observation

/// Samples the SMC and fancurve's status file on the panel's cadence. With a closed lid and the guard on,
/// the closed-panel loop also checks the status halfway to the next tick.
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
    @ObservationIgnored var serviceNotInstalled: () -> Bool = { false }
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var readLidState: (() -> Bool?)?

    @ObservationIgnored private let sample: @Sendable (Bool) async -> SMCSample
    @ObservationIgnored private let client: DaemonClient
    /// The status file at `now`; the second date is the last wake, while a file from before it may still count.
    @ObservationIgnored private let loadStatus: (Date, Date?) -> FancurveStatus?
    /// Who holds the fans as the SMC reads them, read only while no fancurve is running: the card says who has them.
    @ObservationIgnored private let handback: @Sendable () async -> FanHandback.Reading
    @ObservationIgnored private var handbackNow: FanHandback.Reading?
    @ObservationIgnored private let rings: any MonitorRings
    @ObservationIgnored private let detector: any CallDetecting
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var panelOpen = false
    @ObservationIgnored private var batteryShown = false
    @ObservationIgnored private var ticking = false
    /// A wake asked for a read while one was in flight: the loop reads again at once.
    @ObservationIgnored private var tickAgain = false
    /// The last wake, when fancurve was running before it: its status file may still be the one from before the sleep.
    @ObservationIgnored private var wokeAt: Date?
    /// Whether fancurve was running when the Mac went to sleep: a tick between the wake and `didWake` may already have
    /// read the old file as stale.
    @ObservationIgnored private var runningAtSleep: Bool?
    /// The status is the one from before the sleep, let through by the wake's grace: shown, but nothing is decided on it.
    @ObservationIgnored private(set) var statusFromBeforeWake = false
    @ObservationIgnored private var smc = SMCSample()
    @ObservationIgnored private var lastSample = Date.distantPast
    @ObservationIgnored private var curve = Curve.standard
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var notifier: EventNotifier
    @ObservationIgnored private var maxCooling = MaxCoolingGate()
    @ObservationIgnored private var lidActivity: LidActivity?
    @ObservationIgnored private var lidLeaseAt = ContinuousClock.Instant.now
    @ObservationIgnored private var lidRenewing = false
    @ObservationIgnored private var lidRenewFailed = false
    @ObservationIgnored private var lidWasEngaged = false
    @ObservationIgnored private(set) var lidGuardPolling = LidGuardPolling()
    @ObservationIgnored private(set) var lidGuardActivity: LidActivity?
    @ObservationIgnored private var lidGuardDisplay = LidGuardDisplay()
    @ObservationIgnored private var lidGuardDisplaySending = false
    @ObservationIgnored private var lidGuardQuestions: LidGuardQuestions
    @ObservationIgnored private var lidGuardQuestion: Double?
    @ObservationIgnored private let lidGuardNotices: LidGuardNotice.Delivery
    @ObservationIgnored private var lidGuardAnswering = false
    @ObservationIgnored private var lidGuardNotificationsAllowed: Bool?
    @ObservationIgnored private var lidGuardPermissionAt = ContinuousClock.Instant.now
    @ObservationIgnored private var lidGuardCheckingPermission = false
    @ObservationIgnored private var lidNoticeAt: Double = 0
    @ObservationIgnored private var manualEnded: Date?
    @ObservationIgnored private var lastDuration = ManualDuration.untilSwitchBack
    /// When the app last sent `manual`: fancurve's status shows it only from its next cycle.
    @ObservationIgnored private(set) var manualSent: Date?
    @ObservationIgnored private var status: FancurveStatus?
    @ObservationIgnored private var processesAt = Date.distantPast
    /// One `procs` at a time, so a slow reply is never overwritten by an older one or piled up.
    @ObservationIgnored private var processesTask: Task<Void, Never>?
    @ObservationIgnored private var shortRingsAt = Date.distantPast
    @ObservationIgnored private var longRingsAt = Date.distantPast
    @ObservationIgnored private var readingShort = false
    @ObservationIgnored private var readingLong = false
    @ObservationIgnored private var readingPower = false
    @ObservationIgnored private var powerAt = Date.distantPast
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    #if DEBUG
    var refreshing: Bool { processesTask != nil || readingShort || readingLong || readingPower }
    #endif
    /// Quiet during calls. The clock also counts sleep, like fancurve's lease.
    @ObservationIgnored private lazy var calls = CallController(
        detector: detector,
        setting: defaults.string(forKey: CallSetting.defaultsKey).flatMap(CallSetting.init) ?? .ask,
        clock: { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 },
        heldBefore: defaults.bool(forKey: Self.heldKey),
        persistHeld: { [defaults] in defaults.set($0, forKey: Self.heldKey) },
        perform: { [weak self] in self?.perform($0) })
    /// Keep awake, the app's own. Its observers and assertions exist only while it is on.
    let awake: KeepAwake.Controller
    /// The charger: what the Mac uses and what the charger gives. Its observer and timer exist only while they are needed.
    let charger: Charger.Controller
    /// A charger shortcut is pending until the panel handles it.
    private(set) var batteryRequests = 0
    private(set) var lidRequests = 0
    /// Whether the quiet was held until it was turned off (Stay Quiet, Quiet Fans with no call) when the app last ran.
    static let heldKey = "quietHeld"
    /// Commands go to fancurve one at a time, in the order they were sent: the exchange itself runs off the main thread.
    @ObservationIgnored private let outbox: AsyncStream<String>.Continuation
    /// Commands waiting while fancurve is slow or gone; past this the oldest is dropped, and logged (`ClientLog.dropped`).
    /// One is sent a minute, or on a click: it takes a fancurve hung for an hour to reach it.
    static let outboxLimit = 64

    private nonisolated static func readSMC(_ sensors: Bool) async -> SMCSample {
        await SMCReader.shared.sample(sensors: sensors)
    }

    private nonisolated static func readHandback() async -> FanHandback.Reading {
        await SMCReader.shared.handback()
    }

    init(sample: @escaping @Sendable (Bool) async -> SMCSample = MonitorStore.readSMC,
         detector: any CallDetecting = MicrophoneWatcher(), rings: any MonitorRings = RingReader(),
         client: DaemonClient = DaemonClient(), defaults: UserDefaults = .standard,
         loadStatus: @escaping (Date, Date?) -> FancurveStatus? = { FancurveStatus.load(now: $0, wokeAt: $1, includingStopped: true) },
         handback: @escaping @Sendable () async -> FanHandback.Reading = MonitorStore.readHandback,
         awake backend: any KeepAwake.Backend = KeepAwake.LiveBackend(),
         charger chargerBackend: any Charger.Backend = Charger.LiveBackend(),
         lidGuardNotices: LidGuardNotice.Delivery = .live) {
        self.defaults = defaults
        self.lidGuardNotices = lidGuardNotices
        lidGuardQuestions = LidGuardQuestions(lastHandled: defaults.object(forKey: LidGuardQuestions.defaultsKey) as? Double)
        awake = KeepAwake.Controller(backend: backend, defaults: defaults)
        charger = Charger.Controller(backend: chargerBackend)
        notifier = EventNotifier(notified: defaults.object(forKey: EventNotifier.defaultsKey) as? Int)
        self.client = client
        self.loadStatus = loadStatus
        self.handback = handback
        self.sample = sample
        self.detector = detector
        self.rings = rings
        let (requests, outbox) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(Self.outboxLimit))
        self.outbox = outbox
        Task { [weak self] in
            for await request in requests { await self?.deliver(request) }
        }
    }

    deinit {
        loop?.cancel()
        outbox.finish()
    }

    var actions: PanelActions {
        PanelActions(
            setProfile: { [weak self] source, profile in self?.send(DaemonClient.profile(source, profile)) },
            setManual: { [weak self] percent, timer in
                if case .choice(let duration) = timer { self?.lastDuration = duration }
                self?.manualSent = .now
                self?.send(DaemonClient.manual(percent: percent, timer: timer))
            },
            backToProfile: { [weak self] in self?.send(DaemonClient.auto) },
            setKeepAwake: { [weak self] on in self?.send(DaemonClient.keepAwake(on)) },
            setLidAwake: { [weak self] on in
                self?.send(on ? DaemonClient.lidLease(renew: false, external: LidActivity.externalDisplay()) : DaemonClient.lidOff)
            },
            setLidGuard: { [weak self] in self?.send(DaemonClient.lidGuard($0)) },
            setLidTrip: { [weak self] degrees in self?.send(DaemonClient.lidTrip(degrees)) },
            awakeChoose: { [weak self] in self?.awake.choose($0) },
            awakeSet: { [weak self] in self?.awake.set($0) },
            setEnergyMode: { [weak self] source, mode in self?.send(DaemonClient.energyMode(source, mode)) },
            askQuit: { [weak self] process, kind in self?.ask(process, kind) },
            answer: { [weak self] sheet, action in self?.answer(sheet, action) },
            answerCall: { [weak self] in self?.answerCall($0) },
            answerEnd: { [weak self] in self?.answerEnd(stay: $0) },
            endQuiet: { [weak self] in self?.endQuiet() },
            setQuiet: { [weak self] in self?.calls.setQuiet($0) },
            setCalls: { [weak self] in self?.setCalls($0) },
            setChargerNotice: { [weak self] in self?.setChargerNotice($0) },
            batteryVisible: { [weak self] in self?.setBatteryShown($0) },
            retryPowerHistory: { [weak self] in self?.refreshPowerHistory(.now, force: true) },
            handledBatteryRequest: { [weak self] in self?.batteryRequests = 0 },
            handledLidRequest: { [weak self] in self?.lidRequests = 0 })
    }

    /// The microphone is in use, whatever "During calls" says. One that could not be read counts as in use.
    var inCall: Bool { calls.reading != .free }
    var hasMicrophoneReading: Bool { calls.reading != .unknown }
    /// The detector has given its first reading: before it, `unknown` only means "not read yet".
    var microphoneRead: Bool { calls.firstReading }
    var currentStatus: FancurveStatus? { status }

    var callIdle: Bool { calls.reading == .free && calls.machine.phase == .idle }
    /// Quiet is held until it is turned off (Stay Quiet, or Quiet Fans with no call), whatever the microphone says.
    var quietHeld: Bool { calls.machine.phase == .held }
    var serviceStatus: StatusV2? { status?.v2 }

    /// "Quiet Fans" or "Not Now", from the card or the notification.
    func answerCall(_ quiet: Bool) { calls.answer(quiet: quiet) }

    /// "Stay Quiet" or "Back to Normal", from the card or the notification at the end of a call.
    func answerEnd(stay: Bool) { calls.answerEnd(stay: stay) }

    /// "End Now", and before the service is removed: no renewal for the rest of the call.
    func endQuiet() { calls.endNow() }

    private func setCalls(_ setting: CallSetting) {
        defaults.set(setting.rawValue, forKey: CallSetting.defaultsKey)
        calls.setting = setting
        publish(.now)
    }

    private func perform(_ effect: CallQuiet.Effect) {
        switch effect {
        // With a Focus on, the badge and the card in the panel ask; no notification.
        case .ask(let app):
            if UserBusy.focusOn() {
                AppLog.calls.notice("no notification: a Focus is on, the menu bar badge and the panel ask")
            } else {
                CallNotice.post(app: app)
            }
        // With the panel open its card asks; with it closed the notification does, unless a Focus is on.
        case .confirm:
            if panelOpen {
                AppLog.calls.notice("no notification: the panel is open, its card asks")
            } else {
                notifyEnd(seconds: Int(CallQuiet.confirmFor))
            }
        case .withdraw: CallNotice.withdraw()
        case .send(let command): send(command)
        }
    }

    /// The question at the end of a call as a notification, for the seconds it has left; none with a Focus on.
    private func notifyEnd(seconds: Int) {
        if UserBusy.focusOn() {
            AppLog.calls.notice("no notification: a Focus is on, the menu bar badge and the panel ask")
        } else {
            CallNotice.postEnd(seconds: seconds)
        }
    }

    func start() {
        awake.onChange = { [weak self] in self?.publish(.now) }
        awake.restore()
        charger.onChange = { [weak self] in self?.publish(.now) }
        charger.alertsOn = { [defaults] in defaults.object(forKey: Charger.noticeKey) as? Bool ?? true }
        charger.onAlert = { ChargerNotice.post($0) }
        charger.start()
        calls.onChange = { [weak self] in self?.publish(.now) }
        calls.start()
        startPolling()
    }

    private func startPolling(readImmediately: Bool = true) {
        // A read already in flight observes the new cadence on return.
        guard !ticking else { return }
        loop?.cancel()
        loop = Task { [weak self] in
            if !readImmediately, let cadence = self?.pollCadence {
                try? await Task.sleep(for: cadence.interval, tolerance: cadence.tolerance)
            }
            var statusOnly = false
            while !Task.isCancelled {
                let wasOpen = self?.panelOpen
                self?.ticking = true
                await self?.tick(statusOnly: statusOnly)
                self?.ticking = false
                guard let open = self?.panelOpen else { return }
                if open != wasOpen || self?.tickAgain == true {
                    self?.tickAgain = false
                    self?.lastSample = .distantPast
                    statusOnly = false
                    continue
                }
                // Give a question its 20 s window without doubling closed-panel SMC reads or UI updates.
                statusOnly = !open && self?.lidGuardPolling.active == true && !statusOnly
                guard let cadence = self?.pollCadence else { return }
                try? await Task.sleep(for: cadence.interval, tolerance: cadence.tolerance)
            }
        }
    }

    private var pollCadence: (interval: Duration, tolerance: Duration) {
        lidGuardPolling.cadence(panelOpen: panelOpen)
    }

    func lidChanged(_ closed: Bool?) {
        let active = lidGuardPolling.active
        lidGuardPolling.lidClosed = closed
        updateLidGuardActivity()
        if closed == false && active { checkLidGuardQuestion(nil) }
        guard loop != nil, !panelOpen, active != lidGuardPolling.active else { return }
        // On opening, replace the fast wait with a normal wait, without inserting a status read.
        startPolling(readImmediately: lidGuardPolling.active)
    }

    /// The Mac woke: read the status at once. Until fancurve's first cycle the file is the one from before the sleep,
    /// which counts as fancurve waking for `FancurveStatus.wakeGrace`, not as fancurve stopped.
    func didWake(now: Date = .now) {
        awake.reevaluate()
        charger.reevaluate()
        wokeAt = runningAtSleep ?? (status != nil) ? now : nil
        runningAtSleep = nil
        lastSample = .distantPast
        if ticking { tickAgain = true } else if loop != nil { start() }
    }

    func willSleep() { runningAtSleep = status != nil }

    /// The app quits: Keep awake lets go of every assertion and observer. Its choice stays saved.
    func shutdown() {
        loop?.cancel()
        lidActivity = nil
        lidGuardActivity = nil
        awake.shutdown()
        charger.shutdown()
    }

    /// Live power is read every 2 s with Battery visible. History is read here and on the regular tick.
    func setBatteryShown(_ shown: Bool) {
        batteryShown = shown
        charger.setBatteryVisible(shown && panelOpen)
        if shown { refreshPowerHistory(.now, force: true) }
    }

    func openBattery() { batteryRequests = 1 }

    func openLid() { lidRequests = 1 }

    func answerLidGuard(_ answer: DaemonClient.LidGuardAnswer, question: Double) async {
        guard !lidGuardAnswering else { return }
        // Read now: the first tick may not have run when macOS launches us for this action.
        let now = Date.now
        let current = loadStatus(now, nil)
        guard LidWatchdog.fresh(current, now: now), LidGuardQuestions.answerable(in: current?.v2) == question else {
            if lidGuardQuestions.finish(question) { lidGuardNotices.apply(.withdraw) }
            return
        }
        lidGuardAnswering = true
        defer { lidGuardAnswering = false }
        do {
            try await LidGuardNotice.sendAnswer(answer, command: client.command)
            if lidGuardQuestions.finish(question) { lidGuardNotices.apply(.withdraw) }
        } catch {
            ClientLog.failed(DaemonClient.lidGuardAnswer(answer), error)
            show(error)
        }
    }

    func lidGuardPermissionChanged() {
        lidGuardPermissionAt = .now
        if status?.v2?.lidGuard?.enabled == true { refreshLidGuardPermission() }
    }

    private func refreshLidGuardPermission() {
        guard !lidGuardCheckingPermission, .now >= lidGuardPermissionAt else { return }
        lidGuardCheckingPermission = true
        lidGuardPermissionAt = .now + .seconds(30)
        lidGuardNotices.permission { [weak self] allowed in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lidGuardCheckingPermission = false
                self.lidGuardNotificationsAllowed = allowed
                self.checkLidGuardQuestion(self.lidGuardQuestion)
                if self.panelOpen { self.publish(.now) }
            }
        }
    }

    func clearPowerHistory() {
        data.powerHistory = .ready([])
        powerAt = .distantPast
    }

    private func setChargerNotice(_ on: Bool) {
        defaults.set(on, forKey: Charger.noticeKey)
        publish(.now)
    }

    func setPanelOpen(_ open: Bool) {
        guard open != panelOpen else { return }
        panelOpen = open
        charger.setBatteryVisible(open && batteryShown)
        if open {
            refreshPowerHistory(.now, force: true)
            lidGuardPermissionAt = .now
        }
        // The panel closed with the question still on its card: the notification takes it over for the time left.
        if !open, let left = calls.card?.endsIn, left > 0 { notifyEnd(seconds: left) }
        start()
    }

    /// Whether the chip sensors are read: with no fancurve, while it warms up, or when its status has no reading.
    nonisolated static func readsSensors(status: FancurveStatus?) -> Bool {
        status == nil || status?.warming == true || status?.reading == nil
    }

    func tick(now: Date = .now, statusOnly: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !statusOnly, let readLidState { lidChanged(readLidState()) }
        let status = readStatus(now)
        checkLidGuard(status, now: now, reportDisplay: !statusOnly)
        if statusOnly && lidGuardPolling.active { return }
        // Release immediately on loss of state, even if the fallback SMC read takes time.
        if status == nil && !Task.isCancelled { checkLid(nil, now: now) }
        // Read before the status is taken: no publish meanwhile shows fancurve gone without who has the fans
        let reading = status == nil ? await handback() : nil
        guard !Task.isCancelled else { return }
        take(status, now: now)
        handbackNow = reading
        if let curve = status?.curve { self.curve = curve }
        if let status { checkLid(status, now: now) }
        notify(status, now: now)
        calls.tick(available: status?.v2?.quiet != nil, reported: status?.v2?.isQuiet == true)
        // With the panel open the SMC is read every other second: the ticks in between only move the countdown.
        if now.timeIntervalSince(lastSample) >= (panelOpen ? 1.9 : 0) {
            // The chip sensors are read only while fancurve can't give the reading.
            let needsSensors = Self.readsSensors(status: status)
            let sample = await self.sample(needsSensors)
            guard !Task.isCancelled else { return }
            smc = sample
            lastSample = now
            history.append(HistorySample(
                time: now, average: status.flatMap { $0.warming ? nil : $0.average },
                reading: status?.reading ?? (needsSensors ? sample.hottest?.value : nil),
                fans: sample.fans.map(\.current), level: status.map { ($0.curve ?? curve).clamped($0.level) }))
        }
        if panelOpen {
            refreshData(now)
            refreshPowerHistory(now)
        }
        publish(now)
    }

    func resetLidWatchdog() {
        lidWasEngaged = false
        lidRenewFailed = false
        lidLeaseAt = .now
        lidActivity = nil
        awake.inhibitForLid(false)
    }

    private func readStatus(_ now: Date) -> FancurveStatus? {
        let reading = loadStatus(now, wokeAt)
        if reading?.state == .stopped {
            resetLidWatchdog()
            return nil
        }
        return reading
    }

    private func checkLid(_ status: FancurveStatus?, now: Date) {
        if serviceNotInstalled() {
            resetLidWatchdog()
            return
        }
        let lid = status?.v2?.lidAwake
        let fresh = LidWatchdog.fresh(status, now: now)
        if fresh, let lid { lidWasEngaged = lid.enabled || lid.regime }
        let release = LidWatchdog.releaseKeepAwake(
            engaged: lidWasEngaged, fresh: fresh, failed: lidRenewFailed, level: lid?.level ?? 0)
        let knownSession = awake.inhibitForLid(release)
        let onScreen = fresh && lid?.enabled == true && (knownSession ?? KeepAwake.sessionNow().onScreen)
        if lid?.armed == true && onScreen {
            if lidActivity == nil { lidActivity = LidActivity() }
        } else {
            lidActivity = nil
        }
        guard onScreen, (lid?.level ?? 0) < 2 else {
            lidLeaseAt = .now
            if fresh, lid?.enabled != true { lidRenewFailed = false }
            return
        }
        guard !lidRenewing, .now >= lidLeaseAt else { return }
        lidLeaseAt = .now.advanced(by: .seconds(30))
        lidRenewing = true
        send(DaemonClient.lidLease(renew: true, external: LidActivity.externalDisplay()))
    }

    private func updateLidGuardActivity() {
        if lidGuardPolling.active {
            if lidGuardActivity == nil {
                lidGuardActivity = LidActivity(reason: "Check for closed-lid heat questions")
            }
        } else {
            lidGuardActivity = nil
        }
    }

    private func checkLidGuard(_ status: FancurveStatus?, now: Date, reportDisplay: Bool) {
        let v2 = status?.v2
        let removed = serviceNotInstalled()
        let enabled = v2?.lidGuard?.enabled == true && !removed
        lidGuardPolling.step = enabled ? v2?.lidGuard?.state : nil
        updateLidGuardActivity()
        if enabled { refreshLidGuardPermission() }
        let fresh = LidWatchdog.fresh(status, now: now)
        // The daemon can already be asking before the kernel notification reaches the app.
        checkLidGuardQuestion(enabled && fresh ? LidGuardQuestions.question(in: v2) : nil)
        if reportDisplay, !lidGuardDisplaySending, v2 != nil || removed,
           let external = lidGuardDisplay.update(enabled: enabled, now: .now, online: {
            guard fresh, KeepAwake.sessionNow().onScreen else { return nil }
            return LidActivity.externalDisplay()
        }) {
            lidGuardDisplaySending = true
            send(DaemonClient.lidGuardDisplay(external))
        }
    }

    private func checkLidGuardQuestion(_ question: Double?) {
        lidGuardQuestion = question
        let before = lidGuardQuestions.lastHandled
        let change = lidGuardQuestions.update(question: question, allowed: lidGuardNotificationsAllowed)
        if let handled = lidGuardQuestions.lastHandled, handled != before {
            defaults.set(handled, forKey: LidGuardQuestions.defaultsKey)
        }
        if let change { lidGuardNotices.apply(change) }
    }

    private func take(_ status: FancurveStatus?, now: Date) {
        self.status = status
        // Only the wake's grace lets a stale file through.
        statusFromBeforeWake = status.map { abs(now.timeIntervalSince1970 - $0.updated) > FancurveStatus.staleAfter } ?? false
    }

    private func publish(_ now: Date) {
        if status?.isSafetyMaximum != true { manualEnded = nil }
        var updated = PanelModel.make(
            status: status, smc: smc, fallbackCurve: curve, now: now, manualEnded: manualEnded, lastDuration: lastDuration,
            call: calls.card, calls: calls.setting, quiet: calls.machine.phase, handback: handbackNow, awake: awake.snapshot,
            charger: charger.snapshot, chargerNotice: defaults.object(forKey: Charger.noticeKey) as? Bool ?? true)
        updated.lidGuardNotificationsOff = lidGuardNotificationsAllowed == false
        model = updated
        onChange?()
    }

    /// The "Max cooling on" notification, once per event, when the reading after the event's still shows max cooling.
    private func notify(_ status: FancurveStatus?, now: Date) {
        var event = false
        if let v2 = status?.v2 {
            let guardEvent = v2.lidGuard?.acted
            if let acted = LidGuardNotice.actedToTell(v2, now: now, defaults: defaults) {
                LidGuardNotice.acted(acted)
            }
            if let lid = v2.lidAwake {
                if lid.level == 1, v2.energyMode?.ac == 1, let trip = lid.trip, trip.time > lidNoticeAt,
                   guardEvent?.time != trip.time {
                    lidNoticeAt = trip.time
                    LidNotice.lowPower()
                }
            }
            if let slept = LidNotice.sleepToTell(v2, told: lidNoticeAt, now: now) {
                lidNoticeAt = slept
                LidNotice.slept(at: slept)
            }
            if let shutdown = v2.lastShutdown, LidNotice.markShutdownSeen(shutdown, bootedAt: LidNotice.bootedAt, defaults: defaults) {
                LidNotice.shutdown()
            }
        }
        if let v2 = status?.v2, let time = notifier.manualEnded(by: v2.event, ring: { RingFile.events() }) {
            defaults.set(notifier.notified, forKey: EventNotifier.defaultsKey)
            manualEnded = Date(timeIntervalSince1970: time)
            event = true
        }
        if maxCooling.reading(event: event, maximum: status?.isSafetyMaximum == true, updated: status?.updated),
           let profile = status?.v2?.profile {
            MaxCoolingNotice.post(profile: profile, fansBy: status?.whoHasFans)
        }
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
        if !readingShort, now.timeIntervalSince(shortRingsAt) >= 10 {
            readingShort = true
            shortRingsAt = now
            // Only the records written since the last read; what has not changed is left alone, so nothing redraws.
            Task { [weak self, rings] in
                let (temps, events) = await rings.short(in: RingFile.directory)
                if let temps { self?.data.rings.temps5s = temps }
                if let events { self?.data.rings.events = events }
                self?.readingShort = false
            }
        }
        if !readingLong, now.timeIntervalSince(longRingsAt) >= 60 {
            readingLong = true
            longRingsAt = now
            Task { [weak self, rings] in
                let (temps, procs) = await rings.long(in: RingFile.directory)
                if let temps { self?.data.rings.temps1m = temps }
                if let procs { self?.data.rings.procs = procs }
                self?.readingLong = false
            }
        }
    }

    /// One in-flight ring read, only while Battery is visible. A new minute does not redraw an unchanged ring.
    private func refreshPowerHistory(_ now: Date, force: Bool = false) {
        guard panelOpen, batteryShown, !readingPower, force || now < powerAt || now.timeIntervalSince(powerAt) >= 60 else { return }
        readingPower = true
        powerAt = now
        if force, data.powerHistory == .failed { data.powerHistory = .loading }
        Task { [weak self, rings] in
            let result = await rings.power(in: RingFile.directory)
            guard let self else { return }
            // Remove clears powerAt so an in-flight read cannot bring the deleted records back.
            if self.powerAt == now, self.data.powerHistory != result { self.data.powerHistory = result }
            self.readingPower = false
        }
    }

    /// Queues a command: see `outbox`.
    private func send(_ request: String) {
        if case .dropped(let oldest) = outbox.yield(request) {
            if oldest.hasPrefix("lid-awake renew ") { lidRenewing = false }
            if oldest.hasPrefix(DaemonClient.lidGuardDisplayPrefix) { lidGuardDisplaySending = false }
            ClientLog.dropped(oldest, limit: Self.outboxLimit)
        }
    }

    /// Sends a command, then reads the status again until fancurve has written a new one (it applies the command in its
    /// next cycle, up to about a second later), for 3 s at most. The next command does not wait for that.
    private func deliver(_ request: String) async {
        let renew = request.hasPrefix("lid-awake renew ")
        let guardDisplay = request.hasPrefix(DaemonClient.lidGuardDisplayPrefix)
        defer {
            if renew { lidRenewing = false }
            if guardDisplay { lidGuardDisplaySending = false }
        }
        do {
            let before = status?.updated
            try await client.command(request)
            ClientLog.commandWent()
            if guardDisplay { return }
            if renew {
                lidRenewFailed = false
                return
            }
            Task {
                let deadline = ContinuousClock.now + Self.confirmLimit
                repeat {
                    try? await Task.sleep(for: .milliseconds(300))
                    let now = Date.now
                    take(readStatus(now), now: now)
                    publish(.now)
                } while status?.updated == before && ContinuousClock.now < deadline
            }
        } catch {
            ClientLog.failed(request, error)
            if guardDisplay { return }
            if renew {
                lidRenewFailed = true
                awake.inhibitForLid(lidWasEngaged)
            } else {
                if request.hasPrefix("lid-awake ac "), lidWasEngaged {
                    lidRenewFailed = true
                    awake.inhibitForLid(true)
                }
                show(error)
            }
        }
    }

    static let confirmLimit: Duration = .seconds(3)

    private func show(_ error: any Error) {
        notice = EnergyModeError.notice(for: error) ?? DaemonClient.notice(for: error, emergencyOn: curve.emergencyOn)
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
