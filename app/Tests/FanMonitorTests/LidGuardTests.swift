import Foundation
import Testing
@testable import FanMonitor

struct LidGuardTests {
    private static let time = Samples.now.timeIntervalSince1970 - 20

    private static func payload(
        enabled: Bool = true, state: String = "idle", asking: Double? = nil, held: Bool = false,
        sleepDisabled: Bool = false, action: String? = nil, lowPower: Bool = false, wokeAt: Double? = nil
    ) -> [String: Any] {
        let acted = action.map {
            ["action": $0, "reason": "average", "low_power": lowPower, "time": time, "woke_at": wokeAt as Any? ?? NSNull()]
        }
        return ["enabled": enabled, "state": state, "asking_since": asking as Any? ?? NSNull(), "held": held,
                "sleep_disabled": sleepDisabled, "acted": acted as Any? ?? NSNull()]
    }

    private static func status(_ guardPayload: [String: Any], closed: Bool = true, changes: [String: Any] = [:]) -> FancurveStatus? {
        var fields: [String: Any] = ["lid_guard": guardPayload, "lid": ["closed": closed]]
        fields.merge(changes) { $1 }
        return Samples.status(Samples.v2(fields))
    }

    @Test func optionalAndFutureGuardValuesKeepTheRestOfStatus() throws {
        let old = try #require(Samples.status(Samples.v2())?.v2)
        #expect(old.lidGuard == nil)
        let v2 = try #require(Self.status(Self.payload(state: "future_step", action: "future_action"))?.v2)
        let guardStatus = try #require(v2.lidGuard)
        #expect(v2.profile == .moderate)
        #expect(guardStatus.enabled && guardStatus.state == .unknown)
        #expect(guardStatus.acted?.action == .unknown)
        #expect(guardStatus.acted?.isRecent(at: Samples.now) == false)
        let known = try #require(Self.status(Self.payload(state: "asking", asking: Self.time, action: "low_power"))?.v2?.lidGuard)
        #expect(known.state == .asking && known.askingSince == Self.time && known.acted?.action == .lowPower)
    }

    @Test func questionLifetimesUseTheOpenQuestionEvenInDarkWake() {
        let time = Self.time
        let question = Self.status(Self.payload(state: "asking", asking: time), changes: ["dark": true])?.v2
        let asked = LidGuardQuestions.question(in: question)
        #expect(asked == time)
        var notices = LidGuardQuestions()
        #expect(notices.update(question: asked, allowed: nil) == nil)
        #expect(notices.update(question: asked, allowed: true) == .post(time))
        #expect(notices.update(question: asked, allowed: true) == nil)

        var relaunched = LidGuardQuestions(lastHandled: notices.lastHandled)
        #expect(relaunched.update(question: asked, allowed: true) == nil)
        #expect(relaunched.finish(time) == true)
        #expect(relaunched.update(question: asked, allowed: true) == nil)

        let answered = Self.status(Self.payload(state: "asking", asking: time, held: true))?.v2
        let movedOn = Self.status(Self.payload(state: "low_power", asking: time))?.v2
        #expect(LidGuardQuestions.answerable(in: movedOn) == time)
        let sleeping = Self.status(Self.payload(state: "sleep", asking: time))?.v2
        #expect(LidGuardQuestions.answerable(in: sleeping) == nil)
        let opened = Self.status(Self.payload(state: "asking", asking: time), closed: false)?.v2
        let disabled = Self.status(Self.payload(enabled: false, state: "asking", asking: time))?.v2
        for ended in [answered, movedOn, sleeping, opened, disabled] {
            var active = notices
            let current = LidGuardQuestions.question(in: ended)
            #expect(current == nil)
            #expect(active.update(question: current, allowed: true) == .withdraw)
            #expect(active.update(question: current, allowed: true) == nil)
        }
        #expect(notices.update(question: asked, allowed: false) == .withdraw)
        #expect(notices.update(question: asked, allowed: false) == nil)
        #expect(notices.update(question: time + 30, allowed: true) == .post(time + 30))
        #expect(notices.finish(time) == false)
    }

    @Test @MainActor func coldLaunchAnswerUsesTheDaemonAndLateReplyIsQuiet() async throws {
        let time = Self.time
        var reading = Self.status(Self.payload(state: "asking", asking: time))
        reading?.updated = Date.now.timeIntervalSince1970
        let daemon = try FakeDaemon { $0 == "lid-guard-answer keep" ? "error not asking" : "ok" }
        let name = "lid-guard-answer-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(time, forKey: LidGuardQuestions.defaultsKey)
        let store = MonitorStore(detector: SilentDetector(), client: DaemonClient(path: daemon.path),
                                 defaults: defaults, loadStatus: { _, _ in reading },
                                 awake: FakeAwakeBackend(), charger: FakeChargerBackend())

        await store.answerLidGuard(.keep, question: time)
        #expect(daemon.requests == ["lid-guard-answer keep"])
        #expect(store.notice == nil)

        reading = Self.status(Self.payload(state: "asking", asking: time + 30))
        reading?.updated = Date.now.timeIntervalSince1970
        await store.answerLidGuard(.sleep, question: time)
        #expect(daemon.requests == ["lid-guard-answer keep"])
        #expect(store.notice == nil)
        await store.answerLidGuard(.sleep, question: time + 30)
        #expect(daemon.requests == ["lid-guard-answer keep", "lid-guard-answer sleep"])
        #expect(store.notice == nil)
        #expect(DaemonClient.lidGuard(true) == "lid-guard on")
        #expect(DaemonClient.lidGuard(false) == "lid-guard off")
    }

    @Test @MainActor func lidNotificationsSwitchActivityAndCadence() async throws {
        var reading = Self.status(Self.payload(), closed: false)
        let suite = "lid-guard-polling-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MonitorStore(
            sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
            defaults: defaults, loadStatus: { _, _ in reading }, awake: FakeAwakeBackend(), charger: FakeChargerBackend(),
            lidGuardNotices: .init(permission: { $0(false) }, apply: { _ in }))
        defer { store.shutdown() }

        store.lidChanged(false)
        await store.tick(now: Samples.now)
        #expect(store.lidGuardActivity == nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false) == (.seconds(5), .seconds(1)))
        #expect(store.lidGuardPolling.cadence(panelOpen: true) == (.seconds(1), .milliseconds(100)))

        // The native callback can activate polling before the daemon publishes a lid change.
        store.lidChanged(true)
        #expect(store.lidGuardActivity != nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false) == (.milliseconds(2500), .milliseconds(100)))

        store.lidChanged(false)
        #expect(store.lidGuardActivity == nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false) == (.seconds(5), .seconds(1)))

        reading = Self.status(Self.payload(enabled: false))
        await store.tick(now: Samples.now)
        store.lidChanged(true)
        #expect(store.lidGuardActivity == nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false) == (.seconds(5), .seconds(1)))
    }

    @Test @MainActor func desktopSkipsClamshellRegistrationAndUnreadableLidUsesGuardStep() {
        #expect(!LidStateObserver.canObserve(hasProperty: false, hasBattery: false))
        #expect(LidStateObserver.canObserve(hasProperty: true, hasBattery: false))
        #expect(LidStateObserver.canObserve(hasProperty: false, hasBattery: true))
        #expect(!LidGuardPolling(step: .idle).active)
        #expect(LidGuardPolling(step: .asking).active)
        #expect(LidGuardPolling(step: .lowPower).active)
        #expect(!LidGuardPolling(lidClosed: false, step: .asking).active)
        #expect(!LidGuardPolling(lidClosed: true).active)
    }

    @Test @MainActor func aDaemonQuestionPostsOnANormalTickWithTheLocalLidOpen() async throws {
        var reading = Self.status(Self.payload(), closed: false)
        var changes: [LidGuardQuestions.Change] = []
        var statusReads = 0
        let suite = "lid-guard-open-question-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MonitorStore(
            sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
            defaults: defaults, loadStatus: { _, _ in statusReads += 1; return reading },
            awake: FakeAwakeBackend(), charger: FakeChargerBackend(),
            lidGuardNotices: .init(permission: { $0(true) }, apply: { changes.append($0) }))
        defer { store.shutdown() }
        store.lidChanged(false)
        await store.tick(now: Samples.now)
        reading = Self.status(Self.payload(state: "asking", asking: Self.time), changes: ["dark": true])
        await store.tick(now: Samples.now)
        for _ in 0..<20 where changes.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(changes == [.withdraw, .post(Self.time)])
        #expect(statusReads == 2)
        #expect(store.lidGuardActivity == nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false) == (.seconds(5), .seconds(1)))
    }

    @Test func displayReportsStartRenewAndStopOnce() {
        var display = LidGuardDisplay()
        let start = SuspendingClock.now
        #expect(display.update(enabled: false, now: start, online: { Issue.record("Display sampled while disabled"); return true }) == nil)
        #expect(display.update(enabled: true, now: start, online: { false }) == nil)
        #expect(display.update(enabled: true, now: start, online: { true }) == true)
        #expect(display.update(enabled: true, now: start + .seconds(29), online: { true }) == nil)
        #expect(display.update(enabled: true, now: start + .seconds(30), online: { true }) == true)
        #expect(display.update(enabled: true, now: start + .seconds(31), online: { nil }) == nil)
        #expect(display.update(enabled: true, now: start + .seconds(31), online: { false }) == false)
        #expect(display.update(enabled: true, now: start + .seconds(32), online: { false }) == nil)
        #expect(display.update(enabled: true, now: start + .seconds(33), online: { true }) == true)
        #expect(display.update(enabled: false, now: start + .seconds(34), online: { false }) == nil)
        #expect(display.update(enabled: true, now: start + .seconds(35), online: { false }) == nil)
        #expect(DaemonClient.lidGuardDisplay(true) == "lid-guard-display 90 1")
        #expect(DaemonClient.lidGuardDisplay(false) == "lid-guard-display 90 0")
    }

    @Test func lidPageCapabilitiesAndNotes() {
        let sample = Samples.smc(manual: false)
        let enabled = Self.status(Self.payload())
        var mac = PanelModel.make(status: enabled, smc: sample, fallbackCurve: .standard, now: Samples.now)
        #expect(mac.hasLid && mac.canSetLidGuard && mac.showsLidAwakeControls)
        #expect(LidGuardWords.note(for: mac).contains("20 seconds"))
        mac.lidGuardNotificationsOff = true
        #expect(LidGuardWords.note(for: mac).contains("Notifications are off, so Fan Monitor can’t ask:"))
        mac.lidGuard?.enabled = false
        #expect(mac.canSetLidGuard && !LidGuardWords.note(for: mac).contains("Notifications are off"))
        mac.link = .notRunning
        #expect(!mac.canSetLidGuard && LidGuardWords.note(for: mac) == "Needs fancurve running.")
        mac.link = .ready
        mac.lidGuard = nil
        #expect(!mac.canSetLidGuard && LidGuardWords.note(for: mac) == "Needs a newer fancurve.")
        #expect(LidGuardWords.sleepDisabled(guardOn: true).contains("shuts it down"))
        #expect(!LidGuardWords.sleepDisabled(guardOn: false).contains("shuts it down"))

        let air = PanelModel.make(status: Self.status(Self.payload(), changes: ["fans": []]), smc: SMCSample(),
                                  fallbackCurve: .standard, now: Samples.now)
        #expect(air.fanless && air.hasLid && air.canSetLidGuard && !air.showsLidAwakeControls)
        let desktop = PanelModel.make(status: Samples.status(Samples.v2()), smc: sample, fallbackCurve: .standard,
                                      now: Samples.now, awake: KeepAwake.Snapshot(hasBattery: false))
        #expect(!desktop.hasLid && !desktop.canSetLidGuard && !desktop.showsLidAwakeControls)
    }

    @Test func actedCopyReflectsTheActionAndWakeTime() throws {
        let woke = Samples.now.timeIntervalSince1970 - 5
        let rows: [(String, Bool, Double?, String)] = [
            ("low_power", true, nil, "turned on Low Power."),
            ("sleep", false, woke, "put it to sleep."),
            ("sleep", true, woke, "turned on Low Power and put it to sleep."),
            ("sleep", false, nil, "asked it to sleep."),
            ("sleep", true, nil, "turned on Low Power and asked it to sleep."),
            ("shutdown", true, nil, "requested a shutdown."),
        ]
        for (action, lowPower, wokeAt, suffix) in rows {
            let status = Self.status(Self.payload(action: action, lowPower: lowPower, wokeAt: wokeAt))
            var model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
            let event = try #require(model.recentLidGuardAction)
            #expect(model.statusLine == .lidGuardActed(event))
            let words = LidGuardWords.acted(event)
            #expect(words.contains(Format.time(Date(timeIntervalSince1970: event.time))))
            #expect(words.contains("another app kept it awake") && words.hasSuffix(suffix))
            #expect(LidGuardWords.overview(event).contains("another app kept"))
            model.now = Date(timeIntervalSince1970: (event.wokeAt ?? event.time) + 900)
            #expect(model.recentLidGuardAction == nil)
        }
    }

    @Test func lowPowerNoticeWaitsForConfirmationAndIsOnlyToldOnce() throws {
        let suite = "lid-guard-confirm-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requested = try #require(Self.status(Self.payload(state: "low_power", action: "low_power"))?.v2)
        let confirmed = try #require(Self.status(Self.payload(state: "low_power", action: "low_power", lowPower: true))?.v2)
        let event = try #require(confirmed.lidGuard?.acted)
        #expect(requested.lidGuard?.acted?.time == event.time)
        #expect(LidGuardNotice.actedToTell(requested, now: Samples.now, defaults: defaults) == nil)
        #expect(defaults.object(forKey: "lastNotifiedLidGuard-low_power") == nil)

        let later = Samples.now.addingTimeInterval(5)
        #expect(LidGuardNotice.actedToTell(confirmed, now: later, defaults: defaults) == event)
        #expect(defaults.double(forKey: "lastNotifiedLidGuard-low_power") == event.time)
        #expect(LidGuardNotice.actedToTell(confirmed, now: later, defaults: defaults) == nil)
    }

    @Test(arguments: [0, 1])
    func lowPowerWithoutAConfirmedChangeStaysOutOfNoticesAndSummaries(mode: Int) throws {
        let suite = "lid-guard-no-confirmation-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 0: a write has not taken effect. 1: the mode was already on before the guard asked.
        let status = try #require(Self.status(Self.payload(state: "low_power", action: "low_power"),
                                              changes: ["energy_mode": ["ac": mode, "battery": 0]]))
        let v2 = try #require(status.v2)
        let event = try #require(v2.lidGuard?.acted)
        #expect(LidGuardNotice.actedToTell(v2, now: Samples.now, defaults: defaults) == nil)
        #expect(LidGuardNotice.actedToTell(v2, now: Samples.now.addingTimeInterval(20), defaults: defaults) == nil)
        #expect(defaults.object(forKey: "lastNotifiedLidGuard-low_power") == nil)

        let model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(model.recentLidGuardAction == nil)
        #expect(model.statusLine != .lidGuardActed(event))
        #expect(LidGuardWords.acted(event).isEmpty)
        #expect(LidGuardWords.overview(event).isEmpty)

        let input = Samples.json(Samples.v2(["lid_guard": Self.payload(state: "low_power", action: "low_power"),
                                             "energy_mode": ["ac": mode, "battery": 0]]))
        let report = DiagnosticReport.statusText(String(decoding: input, as: UTF8.self))
        #expect(report.text.contains(#""action":"low_power""#))
        #expect(report.text.contains(#""low_power":false"#))
        #expect(!report.text.contains("turned on Low Power"))
    }

    @Test func confirmedSleepAfterAnUnconfirmedLowPowerRequestOnlyReportsSleep() throws {
        let suite = "lid-guard-sleep-without-low-power-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requested = try #require(Self.status(Self.payload(state: "low_power", action: "low_power"))?.v2)
        #expect(LidGuardNotice.actedToTell(requested, now: Samples.now, defaults: defaults) == nil)
        let status = try #require(Self.status(Self.payload(action: "sleep", wokeAt: Self.time + 5), closed: false))
        let v2 = try #require(status.v2)
        let sleep = try #require(LidGuardNotice.actedToTell(v2, now: Samples.now, defaults: defaults))
        #expect(sleep.action == .sleep && !sleep.lowPower)
        #expect(LidGuardNotice.actedToTell(v2, now: Samples.now, defaults: defaults) == nil)
        #expect(defaults.object(forKey: "lastNotifiedLidGuard-low_power") == nil)

        let model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(model.statusLine == .lidGuardActed(sleep))
        #expect(LidGuardWords.acted(sleep).hasSuffix("put it to sleep."))
        #expect(!LidGuardWords.acted(sleep).contains("Low Power"))
        #expect(LidGuardWords.overview(sleep) == "Slept: another app kept the closed Mac awake.")
    }

    @Test func actionNoticeWaitsForOpenLidAndDeduplicatesLadderSleep() throws {
        let name = "lid-guard-acts-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let slept = Self.payload(action: "sleep", lowPower: true, wokeAt: Self.time + 5)
        let closed = try #require(Self.status(slept)?.v2)
        #expect(LidGuardNotice.actedToTell(closed, now: Samples.now, defaults: defaults) == nil)
        let ladder: [String: Any] = ["enabled": false, "regime": false, "armed": false, "level": 0, "latched": false,
                                     "threshold": 90, "slept_for_heat": true, "slept_at": Self.time + 1, "woke_at": Self.time + 5]
        let status = try #require(Self.status(slept, closed: false, changes: ["lid_awake": ladder]))
        let open = try #require(status.v2)
        #expect(open.lidAwake?.recentSleep(at: Samples.now) == Self.time + 1)
        #expect(LidNotice.sleepToTell(open, told: 0, now: Samples.now) == nil)
        let model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(model.recentLidSleep == nil)
        #expect(LidGuardNotice.actedToTell(open, now: Samples.now, defaults: defaults)?.action == .sleep)
        #expect(LidGuardNotice.actedToTell(open, now: Samples.now, defaults: defaults) == nil)
    }

    @Test func shutdownIsOnlyMarkedAtTheNextBoot() throws {
        let name = "lid-guard-shutdown-boot-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let status = try #require(Self.status(Self.payload(state: "shutdown", action: "shutdown"),
            changes: ["last_shutdown": ["reason": "battery", "time": Self.time]])?.v2)

        #expect(LidGuardNotice.actedToTell(status, now: Samples.now, defaults: defaults) == nil)
        #expect(defaults.object(forKey: LidNotice.shutdownKey) == nil)
        #expect(!LidNotice.markShutdownSeen(status.lastShutdown, bootedAt: nil, defaults: defaults))
        #expect(!LidNotice.markShutdownSeen(status.lastShutdown, bootedAt: Self.time - 10, defaults: defaults))
        #expect(LidNotice.markShutdownSeen(status.lastShutdown, bootedAt: Self.time + 10, defaults: defaults))
        #expect(!LidNotice.markShutdownSeen(status.lastShutdown, bootedAt: Self.time + 20, defaults: defaults))
    }

    @Test @MainActor func fullTicksRecoverBothLostClamshellNotifications() async throws {
        let name = "lid-guard-lost-notification-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let status = Self.status(Self.payload())
        let store = MonitorStore(
            sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
            defaults: defaults, loadStatus: { _, _ in status },
            awake: FakeAwakeBackend(), charger: FakeChargerBackend(),
            lidGuardNotices: .init(permission: { $0(false) }, apply: { _ in }))
        defer { store.shutdown() }

        var closed = false
        var reads = 0
        store.readLidState = { reads += 1; return closed }
        await store.tick(now: Samples.now)
        #expect(store.lidGuardActivity == nil)
        closed = true
        await store.tick(now: Samples.now)
        #expect(store.lidGuardActivity != nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false).interval == .milliseconds(2500))
        closed = false
        await store.tick(now: Samples.now, statusOnly: true)
        #expect(reads == 2 && store.lidGuardActivity != nil)
        await store.tick(now: Samples.now)
        #expect(reads == 3 && store.lidGuardActivity == nil)
        #expect(store.lidGuardPolling.cadence(panelOpen: false).interval == .seconds(5))
    }

    @Test func cooledSleepRequestIsNotNotifiedAndRetiresItsQuestion() throws {
        let name = "lid-guard-cooled-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let asking = try #require(Self.status(Self.payload(state: "asking", asking: Self.time))?.v2)
        var questions = LidGuardQuestions()
        #expect(questions.update(question: LidGuardQuestions.question(in: asking), allowed: nil) == nil)
        for step in ["low_power", "idle"] {
            let status = try #require(Self.status(Self.payload(state: step, action: "sleep", lowPower: true), closed: false))
            let v2 = try #require(status.v2)
            #expect(LidGuardNotice.actedToTell(v2, now: Samples.now, defaults: defaults) == nil)
            let model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
            let event = try #require(model.recentLidGuardAction)
            #expect(LidGuardWords.overview(event).hasPrefix("Sleep requested"))
            _ = questions.update(question: LidGuardQuestions.question(in: v2), allowed: true)
            #expect(questions.update(question: LidGuardQuestions.question(in: asking), allowed: true) == nil)
        }
        var relaunched = LidGuardQuestions(lastHandled: questions.lastHandled)
        #expect(relaunched.update(question: LidGuardQuestions.question(in: asking), allowed: true) == nil)

        let confirmed = try #require(Self.status(Self.payload(action: "sleep", wokeAt: Self.time + 5), closed: false)?.v2)
        let told = try #require(LidGuardNotice.actedToTell(confirmed, now: Samples.now, defaults: defaults))
        #expect(confirmed.lidGuard?.state == .idle && confirmed.lidGuard?.acted == told)
        #expect(LidGuardWords.overview(told).hasPrefix("Slept"))
    }

    @Test(arguments: [false, true])
    func byHandUsesTheDaemonsDecisionDuringEitherLidSafeguard(guardRegime: Bool) throws {
        var fields: [String: Any] = ["manual": ["active": true, "percent": 85], "reason": "manual",
                                     "quiet": ["active": true]]
        let regime = Self.payload(enabled: guardRegime, state: guardRegime ? "asking" : "idle")
        if !guardRegime {
            fields["lid_awake"] = ["enabled": true, "armed": true, "regime": true, "level": 1, "threshold": 90, "latched": false]
        }
        let high = try #require(Self.status(regime, changes: fields))
        #expect(high.manual?.percent == 85 && !high.manualSuspended)
        let kept = PanelModel.make(status: high, smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now)
        #expect(kept.hand.isManual && kept.hand.enabled && kept.menu.hand && !kept.menu.quiet)
        #expect(!kept.hand.isSuspended && kept.hand.caption.isEmpty)
        #expect(kept.card.title == "By hand, 85%")
        #expect(kept.fans.allSatisfy { $0.control == "fancurve" })

        fields["reason"] = "curve"
        fields["manual"] = ["active": true, "percent": 20, "until": Samples.now.timeIntervalSince1970 + 300]
        let low = try #require(Self.status(regime, changes: fields))
        #expect(low.manual == nil && low.manualSuspended)
        let cooling = Samples.smc(manual: true)
        let paused = PanelModel.make(status: low, smc: cooling, fallbackCurve: .standard, now: Samples.now)
        fields["manual"] = ["active": false, "percent": 0]
        let automatic = PanelModel.make(status: Self.status(regime, changes: fields), smc: cooling,
                                        fallbackCurve: .standard, now: Samples.now)
        #expect(paused.hand.isManual && paused.hand.isSuspended && paused.hand.enabled)
        #expect(paused.hand.percent == 20 && paused.hand.confirms(20))
        #expect(paused.hand.timer(now: Samples.now) == .remaining(300))
        #expect(!paused.menu.hand && !paused.profile.paused)
        #expect(paused.card == automatic.card && paused.fans == automatic.fans)
        #expect(paused.hand.caption == "The closed-lid safeguards are asking for more cooling than By hand.")
    }

    @Test(arguments: [false, true])
    func guardNoteMatchesApprovedCopy(fanless: Bool) {
        let sample = fanless ? SMCSample() : Samples.smc(manual: false)
        let changes: [String: Any] = fanless ? ["fans": []] : [:]
        let status = Self.status(Self.payload(), changes: changes)
        var model = PanelModel.make(status: status, smc: sample, fallbackCurve: .standard, now: Samples.now)
        let asking = "When another app keeps the Mac awake with the lid closed and no display connected. Fan Monitor asks first. With no answer in 20 seconds it turns on Low Power."
        let withoutAsking = "When another app keeps the Mac awake with the lid closed and no display connected. Notifications are off, so Fan Monitor can’t ask: after 20 seconds it turns on Low Power."
        let sleepAndShutdown = "It can put the Mac to sleep straight away at the sleep limits. If it gets dangerously hot and can’t sleep, it shuts down."
        #expect(model.fanless == fanless)
        #expect(LidGuardWords.note(for: model) == asking + " " + sleepAndShutdown)

        model.lidGuardNotificationsOff = true
        #expect(LidGuardWords.note(for: model) == withoutAsking + " " + sleepAndShutdown)

        model.lidGuard?.sleepDisabled = true
        #expect(LidGuardWords.note(for: model) == withoutAsking)

        model.lidGuardNotificationsOff = false
        #expect(LidGuardWords.note(for: model) == asking)
        model.lidGuard?.enabled = false
        #expect(LidGuardWords.note(for: model) == asking)
        model.lidGuard?.sleepDisabled = false
        model.lidGuardNotificationsOff = true
        #expect(LidGuardWords.note(for: model) == asking + " " + sleepAndShutdown)
    }

    @Test func aMacBookWithoutTheServiceKeepsTheBatteryTabWhenItHasTelemetry() {
        let model = PanelModel.make(status: nil, smc: Samples.smc(manual: false), fallbackCurve: .standard,
                                    now: Samples.now, charger: Charger.Snapshot(state: .unavailable))
        #expect(model.hasLid && model.link == .notRunning)
        #expect(LidGuardWords.note(for: model) == "Needs fancurve running.")
        #expect(PanelTab.visible(charger: model.charger.state) == [.overview, .energy, .battery, .history, .processes])
        #expect(!PanelTab.visible(charger: .absent).contains(.battery))
    }

    @Test func reportOnlyExportsGuardSchemaAndKnownCodes() {
        let report = DiagnosticReport.statusText("""
            {"lid_guard":{"enabled":true,"state":"asking","sleep_disabled":false,"asking_since":17,"held":false,"uid":501,
            "acted":{"action":"sleep","time":18,"woke_at":19,"reason":"average","low_power":true,"name":"privateapp"}}}
            """)
        #expect(report.text.contains("\"lid_guard\"") && report.text.contains("\"action\":\"sleep\""))
        #expect(report.omitted == 2)
        #expect(!report.text.contains("privateapp") && !report.text.contains("501"))
        let guardLogs = ["06/12 09:00:01 lid guard: asking (average)",
                         "06/12 09:00:01 lid guard: closed-lid cooling on",
                         "06/12 09:00:01 lid guard: the sleep path failed",
                         "06/12 09:00:01 lid guard: stopped asking for sleep after temperatures returned to normal"]
        #expect(DaemonLog.reportable(guardLogs) == ["(4 other lines omitted)"])
        let unknown = DiagnosticReport.statusText(#"{"lid_guard":{"state":"privateapp","acted":{"reason":"privateapp"}}}"#)
        #expect(unknown.omitted == 2 && !unknown.text.contains("privateapp"))
    }
}
