import Foundation
import Testing
@testable import FanMonitor

struct AppUpdatesTests {
    @MainActor private final class Options: UpdateOptions {
        var automaticallyChecksForUpdates = false
        private var downloads = false
        var automaticallyDownloadsUpdates: Bool {
            get { automaticallyChecksForUpdates && downloads }
            set { if automaticallyChecksForUpdates { downloads = newValue } }
        }

        var preferences: UpdatePreferences {
            UpdatePreferences(checks: automaticallyChecksForUpdates, downloads: automaticallyDownloadsUpdates)
        }
    }

    @MainActor @Test func toggleWritesBothOptionsAndReflectsSparkleConsent() {
        let options = Options()
        #expect(options.preferences == UpdatePreferences())
        UpdatePreferences.setAutomatic(true, on: options)
        #expect(options.preferences == UpdatePreferences(checks: true, downloads: true))
        #expect(options.preferences.automatic)
        UpdatePreferences.setAutomatic(false, on: options)
        #expect(options.preferences == UpdatePreferences())
        // The standard consent window also lets a user enable just checks.
        options.automaticallyChecksForUpdates = true
        #expect(options.preferences == UpdatePreferences(checks: true, downloads: false))
        #expect(!options.preferences.automatic)
        UpdatePreferences.setAutomatic(false, on: options)
        #expect(options.preferences == UpdatePreferences())
    }

    @MainActor @Test func developmentExecutableDoesNotStartSparkle() {
        #expect(!SparkleController.isDistribution())
        let controller = SparkleController()
        controller.start()
        controller.setAutomatic(true)
        controller.check()
        #expect(!controller.settings.available && !controller.settings.canCheck)
        #expect(controller.settings.preferences == UpdatePreferences())
    }

    @Test func onlyAnOlderIdleServiceCanUpdateAutomatically() throws {
        let app = AppVersion(version: "1.1", build: 4)
        var service = try #require(Samples.status(Samples.v2())?.v2)
        func eligible(idle: Bool = true) -> Bool {
            service.canUpdateService(callIdle: idle, app: app)
        }
        service.service = .init(version: "1.0", build: 9)
        #expect(eligible())
        #expect(!eligible(idle: false))
        service.quiet?.active = true
        #expect(!eligible())
        service.quiet?.active = false
        service.manual.active = true
        #expect(!eligible())
        service.manual.active = false
        #expect(eligible())
        service.service = .init(version: "1.1", build: 3)
        #expect(eligible())
        service.service?.build = 4
        #expect(!eligible())
        service.service?.build = 5
        #expect(!eligible())
        service.service = .init(version: "2.0", build: 1)
        #expect(!eligible())
        service.service = nil
        #expect(eligible()) // The v2 protocol before service version reporting.
        #expect(!service.canUpdateService(callIdle: true, app: nil))
    }

    @Test func `a manual command the app has just sent holds the automatic update back`() throws {
        let app = AppVersion(version: "1.1", build: 4), now = Samples.now
        var service = try #require(Samples.status(Samples.v2())?.v2)
        service.service = .init(version: "1.0", build: 9)
        /// Sent `seconds` ago; the status file does not show the manual yet.
        func eligible(_ seconds: Double?) -> Bool {
            service.canUpdateService(
                callIdle: true, app: app, manualSent: seconds.map { now.addingTimeInterval(-$0) }, now: now)
        }
        #expect(eligible(nil) && eligible(6) && eligible(3600))
        #expect(!eligible(0) && !eligible(5.9))
        // A clock set back counts the same way: it does not hold the update for hours.
        #expect(!eligible(-5.9) && eligible(-3600))
    }

    @MainActor @Test func `the store remembers when it sent manual and no other command`() {
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
                                 loadStatus: { _, _ in nil }, handback: { .init(modes: [0, 0], ftst: 0) })
        store.actions.backToProfile()
        store.actions.setKeepAwake(true)
        #expect(store.manualSent == nil)
        store.actions.setManual(40, .choice(.untilSwitchBack))
        #expect(abs(store.manualSent?.timeIntervalSinceNow ?? 60) < 5)
    }

    @Test func `a hot chip holds the automatic update back for 15 min at most`() throws {
        let app = AppVersion(version: "1.1", build: 4), now = Samples.now
        var service = try #require(Samples.status(Samples.v2())?.v2)
        service.service = .init(version: "1.0", build: 9)
        func wait(hotFor minutes: Double?) -> ServiceUpdateWait? {
            service.serviceUpdateWait(callIdle: true, app: app, hotSince: minutes.map { now.addingTimeInterval(-$0 * 60) }, now: now)
        }
        #expect(wait(hotFor: nil) == nil)
        #expect(wait(hotFor: 0) == .heat && wait(hotFor: 14.9) == .heat)
        #expect(wait(hotFor: 15) == nil && wait(hotFor: 120) == nil)
        // A clock set back does not hold it for hours, and the other waits come first.
        #expect(wait(hotFor: -120) == nil && wait(hotFor: -1) == .heat)
        service.manual.active = true
        #expect(wait(hotFor: 1) == .manual)
        service.manual.active = false
        service.service = .init(version: "1.1", build: 4)
        #expect(wait(hotFor: 1) == .notOlder)
    }

    @Test func `the heat hold starts at the first hot status and ends at the first cool one`() {
        var hold = HeatHold()
        let start = Samples.now
        #expect(hold.update(hot: false, now: start) == nil)
        #expect(hold.update(hot: true, now: start) == start)
        #expect(hold.update(hot: true, now: start + 600) == start)
        #expect(hold.update(hot: false, now: start + 601) == nil)
        #expect(hold.update(hot: true, now: start + 700) == start + 700)
    }

    @Test func `fans above Apple or a hot average hold the update and a cool chip on Apple does not`() {
        let cool: [String: Any] = ["average": 55.0, "reading": 75.0, "level": 0, "curve_level": 0, "target_rpm": 0]
        #expect(Samples.status(Samples.v2(cool))?.heatHoldsServiceUpdate == false)
        // The 10:30 update of 7 Dec: a build, the fans at 4,300 rpm and the chip near 83 °C.
        #expect(Samples.status(Samples.v2(["average": 83.0, "level": 3]))?.heatHoldsServiceUpdate == true)
        #expect(Samples.status(Samples.v2(cool.merging(["level": 1]) { $1 }))?.heatHoldsServiceUpdate == true)
        #expect(Samples.status(Samples.v2(cool.merging(["average": 68.0]) { $1 }))?.heatHoldsServiceUpdate == true)
        #expect(Samples.status(Samples.v2(cool.merging(["reason": "emergency"]) { $1 }))?.heatHoldsServiceUpdate == true)
        let warming = cool.merging(["average": NSNull(), "reading": 70.0, "warming": true]) { $1 }
        #expect(Samples.status(Samples.v2(warming))?.heatHoldsServiceUpdate == true)
    }

    /// An older service, cool or hot, and the decision's inputs around it.
    private static let app = AppVersion(version: "1.1", build: 4)
    private static var cool: [String: Any] {
        ["average": 55.0, "reading": 60.0, "level": 0, "curve_level": 0, "service": ["version": "1.0", "build": 9]]
    }
    private func inputs(_ changes: [String: Any] = [:], fromBeforeWake: Bool = false, callIdle: Bool = true) -> ServiceUpdateDecision.Inputs {
        ServiceUpdateDecision.Inputs(
            link: .needsUpdate, status: Samples.status(Samples.v2(Self.cool.merging(changes) { $1 })), fromBeforeWake: fromBeforeWake,
            callIdle: callIdle, app: Self.app)
    }

    @Test func `the update decision starts on a cool idle older service and says why it waits otherwise`() {
        var decision = ServiceUpdateDecision()
        let now = Samples.now
        let first = decision.step(inputs(), now: now)
        #expect(first.line == nil && first.start)
        let hot = decision.step(inputs(["average": 83.0, "level": 3]), now: now)
        #expect(hot.line == "automatic service update waits: the fans are above Apple's speed or the chip is hot, up to 15 min (level 3, average 83.0 °C)")
        #expect(!hot.start)
        // Said once while it lasts; after the cap it goes ahead, and says so once.
        let again = decision.step(inputs(["average": 84.0, "level": 3]), now: now + 60)
        #expect(again.line == nil && !again.start)
        let after = decision.step(inputs(["average": 84.0, "level": 3]), now: now + StatusV2.heatCap)
        #expect(after.line == "automatic service update goes ahead: still hot after 15 min of waiting" && after.start)
    }

    @Test func `nothing is decided on the status from before the sleep and the wake starts the heat hold again`() {
        var decision = ServiceUpdateDecision()
        let now = Samples.now, hot: [String: Any] = ["average": 83.0, "level": 3]
        let stale = decision.step(inputs(fromBeforeWake: true), now: now)
        #expect(stale.line == nil && !stale.start)
        _ = decision.step(inputs(hot), now: now)
        #expect(decision.heat.since == now)
        decision.wake()
        #expect(decision.heat.since == nil)
        // Hot again after a night asleep: the 15 minutes count from the wake, not from before the sleep.
        let morning = decision.step(inputs(hot), now: now + 8 * 3600)
        #expect(!morning.start)
        #expect(decision.heat.since == now + 8 * 3600)
        let allowed = decision.allows(nil, callIdle: true, manualSent: nil, app: Self.app, now: now + 8 * 3600)
        #expect(!allowed)
    }

    @Test func `the update decision text names the link and each wait`() {
        func text(_ link: DaemonLink, _ wait: ServiceUpdateWait? = nil, hot: Bool = false, readable: Bool = true, inCall: Bool = false) -> String {
            ServiceUpdateDecision.text(link: link, wait: wait, hotSince: hot ? Samples.now : nil, microphoneReadable: readable, inCall: inCall)
        }
        #expect(text(.ready) == "not needed: the service is up to date")
        #expect(text(.notRunning) == "not possible: the service is not running")
        #expect(text(.outdated) == "not possible: the service predates status version 2, Repair updates it")
        #expect(text(.needsUpdate) == "" && text(.needsUpdate, hot: true) == "goes ahead: still hot after 15 min of waiting")
        #expect(text(.needsUpdate, .call, readable: false) == "waits: the microphone could not be read")
        #expect(text(.needsUpdate, .call, inCall: true) == "waits: a call, the microphone is in use")
        #expect(text(.needsUpdate, .call) == "waits: a call, ending once the microphone has been free for 15 s")
        let held = ServiceUpdateDecision.text(link: .needsUpdate, wait: .call, hotSince: nil, microphoneReadable: true, inCall: false, quietHeld: true)
        #expect(held == "waits: quiet is held until it is turned off (Stay Quiet or Quiet Fans)")
        #expect(text(.needsUpdate, .quiet) == "waits: quiet is on" && text(.needsUpdate, .noStatus) == "waits: no status from the service")
    }

    /// A cool, idle Mac with an update Sparkle downloaded in the background, and the panel closed.
    private func staged(
        _ changes: [String: Any] = [:], automatic: Bool = true, panelOpen: Bool = false, callIdle: Bool = true, manualSent: Date? = nil
    ) -> StagedUpdateDecision.Inputs {
        StagedUpdateDecision.Inputs(
            automatic: automatic, panelOpen: panelOpen, status: Samples.status(Samples.v2(Self.cool.merging(changes) { $1 })),
            callIdle: callIdle, manualSent: manualSent)
    }

    @Test func `the downloaded update installs only with the panel closed and no call and no fans by hand and a cool chip`() {
        let now = Samples.now
        func wait(_ inputs: StagedUpdateDecision.Inputs, closedFor closed: Double? = 2, hotFor minutes: Double? = nil) -> StagedUpdateWait? {
            StagedUpdateDecision.wait(
                inputs, closedSince: closed.map { now.addingTimeInterval(-$0 * 60) },
                hotSince: minutes.map { now.addingTimeInterval(-$0 * 60) }, now: now)
        }
        #expect(wait(staged()) == nil)
        #expect(wait(staged(), closedFor: 1) == .panelJustClosed && wait(staged(), closedFor: nil) == .panelJustClosed)
        #expect(wait(staged(), closedFor: 1.99) == .panelJustClosed && wait(staged(), closedFor: 60) == nil)
        // A clock set back does not hold it for hours.
        #expect(wait(staged(), closedFor: -60) == nil && wait(staged(), closedFor: -1) == .panelJustClosed)
        #expect(wait(staged(callIdle: false), closedFor: 1) == .panelJustClosed)
        #expect(wait(staged(panelOpen: true)) == .panel)
        #expect(wait(staged(callIdle: false)) == .call)
        var held = staged(callIdle: false)
        held.quietHeld = true
        #expect(wait(held) == .quiet)
        #expect(wait(staged(["quiet": ["active": true, "until": 1_764_680_150.0]])) == .quiet)
        #expect(wait(staged(["manual": ["active": true, "percent": 60, "until": NSNull()]])) == .manual)
        #expect(wait(staged(manualSent: now - 2)) == .manualJustSent && wait(staged(manualSent: now - 10)) == nil)
        #expect(wait(staged(automatic: false)) == .automaticOff)
        #expect(wait(staged(), hotFor: 0) == .heat && wait(staged(), hotFor: 14.9) == .heat)
        #expect(wait(staged(), hotFor: 15) == nil && wait(staged(), hotFor: -120) == nil)
        // The panel and the call come before the heat.
        #expect(wait(staged(panelOpen: true), hotFor: 1) == .panel && wait(staged(callIdle: false), hotFor: 1) == .call)
        // Without a status no service runs the fans, and the relaunch leaves them alone.
        var none = staged()
        none.status = nil
        #expect(wait(none) == nil)
        none.panelOpen = true
        #expect(wait(none) == .panel)
    }

    @Test func `the downloaded update waits for the panel to stay closed 2 min and each opening restarts the clock`() {
        var decision = StagedUpdateDecision()
        let now = Samples.now
        let open = decision.step(staged(panelOpen: true), now: now)
        #expect(open.line == "downloaded update waits: the panel is open" && !open.install)
        let closed = decision.step(staged(), now: now + 10)
        #expect(closed.line == "downloaded update waits: the panel closed less than 2 min ago" && !closed.install)
        let minute = decision.step(staged(), now: now + 70)
        #expect(minute.line == nil && !minute.install)
        // Opened again 1 min 50 s after closing, closed 10 s later: the 2 minutes count from this close.
        #expect(!decision.step(staged(panelOpen: true), now: now + 120).install)
        #expect(!decision.step(staged(), now: now + 130).install)
        #expect(decision.closedSince == now + 130)
        #expect(!decision.step(staged(), now: now + 190).install)
        let twoMinutes = decision.step(staged(), now: now + 250)
        #expect(twoMinutes.line == "downloaded update installs now" && twoMinutes.install)
        // Everything else must be safe too: a call two minutes after the close still holds it.
        var call = StagedUpdateDecision()
        _ = call.step(staged(), now: now)
        #expect(!call.step(staged(callIdle: false), now: now + StagedUpdateDecision.panelGrace).install)
    }

    @Test func `the downloaded update waits for the heat up to 15 min and says each change once`() {
        var decision = StagedUpdateDecision()
        let now = Samples.now, hot: [String: Any] = ["average": 83.0, "level": 3]
        _ = decision.step(staged(), now: now - StagedUpdateDecision.panelGrace)
        let heat = decision.step(staged(hot), now: now)
        #expect(heat.line == "downloaded update waits: the fans are above Apple's speed or the chip is hot, up to 15 min (level 3, average 83.0 °C)")
        #expect(!heat.install)
        let still = decision.step(staged(hot), now: now + 60)
        #expect(still.line == nil && !still.install)
        let after = decision.step(staged(hot), now: now + StatusV2.heatCap)
        #expect(after.line == "downloaded update installs now: still hot after 15 min of waiting" && after.install)
    }

    @Test func `the downloaded update decides nothing on the status from before the sleep and says nothing before the microphone is read`() {
        var decision = StagedUpdateDecision()
        let now = Samples.now
        var stale = staged()
        stale.fromBeforeWake = true
        let asleep = decision.step(stale, now: now)
        #expect(asleep.line == nil && !asleep.install)
        // The panel clock runs even on the status from before the sleep.
        #expect(decision.closedSince == now)
        var unread = staged(callIdle: false)
        unread.microphoneRead = false
        let first = decision.step(unread, now: now + StagedUpdateDecision.panelGrace)
        #expect(first.line == nil && !first.install)
        _ = decision.step(staged(["average": 83.0, "level": 3]), now: now + StagedUpdateDecision.panelGrace)
        #expect(decision.heat.since == now + StagedUpdateDecision.panelGrace)
        decision.wake()
        #expect(decision.heat.since == nil)
    }

    @Test func `no decision is logged before the first microphone reading`() {
        var decision = ServiceUpdateDecision()
        var first = inputs(callIdle: false)
        first.microphoneRead = false
        let said = decision.step(first, now: Samples.now)
        #expect(said.line == nil && !said.start)
    }

    @Test func `the automatic update stays quiet while an update is at work and says why it skips otherwise`() {
        func gate(activity: ServiceModel.Activity? = nil, attempted: Bool = false, embedded: Bool = true) -> ServiceController.AutomaticGate {
            ServiceController.automaticGate(
                embedded: embedded, activity: activity, attempted: attempted, state: .enabled, canInstall: true, legacy: false)
        }
        #expect(gate() == .go)
        // 7 Dec 11:21: "skipped: already tried since the app started" was logged during the update itself.
        #expect(gate(activity: .updating, attempted: true) == .quiet)
        #expect(gate(activity: .removing) == .skip("another step on the service is at work (removing)"))
        #expect(gate(attempted: true) == .skip("it ran once since the app started and did not bring the new service; Repair tries again"))
        #expect(gate(embedded: false) == .skip("the service is not in the bundle"))
    }
}
