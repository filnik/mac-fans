import Foundation
import Testing
@testable import FanMonitor

struct TwoReadingsTests {
    private func news(_ readings: [Bool], needed: Int = 2) -> [Bool] {
        var streak = Streak()
        streak.needed = needed
        return readings.map { streak.reading($0) }
    }

    @Test func `a condition is news at its second reading in a row and again only after it stopped`() {
        #expect(news([true]) == [false])
        #expect(news([true, true, true, true]) == [false, true, false, false])
        // One reading and gone: never news.
        #expect(news([true, false, true, false, true]) == [false, false, false, false, false])
        #expect(news([true, true, false, true, true]) == [false, true, false, false, true])
        #expect(news([true, true], needed: 1) == [true, false] && news([true, true, true], needed: 3) == [false, false, true])
    }

    @Test func `max cooling is notified when the status after the event still shows it`() {
        /// Each reading as (event, maximum, the status's time).
        func posts(_ readings: [(Bool, Bool, Double?)]) -> [Bool] {
            var gate = MaxCoolingGate()
            return readings.map { gate.reading(event: $0.0, maximum: $0.1, updated: $0.2) }
        }
        // The same status read again is not a second reading; the next one that still shows max cooling is.
        #expect(posts([(true, true, 10), (false, true, 10), (false, true, 11), (false, true, 12)]) == [false, false, true, false])
        // Over by the next reading: no notification, and max cooling later without an event raises none.
        #expect(posts([(true, true, 20), (false, false, 21), (false, true, 22), (false, true, 23)]) == [false, false, false, false])
        // A second event is notified again.
        #expect(posts([(true, true, 20), (false, true, 21), (true, true, 30), (false, true, 31)]) == [false, true, false, true])
        // fancurve gone after the event: nothing.
        #expect(posts([(true, true, 40), (false, false, nil)]) == [false, false])
    }
}

private final class Preferences: PreferenceStore {
    var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

@MainActor
struct BusyUserTests {
    @Test func `a Focus is read from its assertions and from the menu bar item when they cannot be read`() {
        let on = Data(#"{"data":[{"storeAssertionRecords":[{"assertionDetails":{}}]}]}"#.utf8)
        let off = Data(#"{"data":[{"storeAssertionRecords":[]},{}]}"#.utf8)
        #expect(UserBusy.focusOn(assertions: on, menuBarItem: nil))
        #expect(!UserBusy.focusOn(assertions: off, menuBarItem: nil))
        // The file that can be read wins over the menu bar item, also when it is not what was expected.
        #expect(!UserBusy.focusOn(assertions: off, menuBarItem: true) && !UserBusy.focusOn(assertions: Data("[]".utf8), menuBarItem: true))
        #expect(UserBusy.focusOn(assertions: nil, menuBarItem: true))
        #expect(!UserBusy.focusOn(assertions: nil, menuBarItem: false) && !UserBusy.focusOn(assertions: nil, menuBarItem: nil))
    }

    @Test func `an app that keeps the display on counts as busy and one that keeps only the Mac awake does not`() {
        #expect(UserBusy.displayHeld(["PreventUserIdleDisplaySleep": 1, "PreventUserIdleSystemSleep": 1]))
        #expect(UserBusy.displayHeld(["NoDisplaySleepAssertion": 2]))
        // fancurve's own keep-awake stops idle sleep, not the display's.
        #expect(!UserBusy.displayHeld(["PreventUserIdleSystemSleep": 1, "PreventUserIdleDisplaySleep": 0]) && !UserBusy.displayHeld([:]))
    }

    @Test func `the donation is not asked while the user is busy and waits for the next opening`() {
        let start = Date(timeIntervalSince1970: 1_796_000_000), store = Preferences()
        let asker = DonationAsker(prompt: DonationPrompt(store: store, now: start), open: { _ in })
        let due = start.addingTimeInterval(DonationPrompt.interval)
        let menu = MenuBarState(text: "84°", tone: .orange, warning: false, accessibilityLabel: "")
        asker.panelOpened(sheetOpen: false, menu: menu, now: due, busy: true)
        #expect(!asker.showing)
        // Not a Not Now: nothing was answered, so the next opening asks.
        asker.panelClosed(now: due)
        #expect(DonationPrompt(store: store, now: due).nextAsk == due)
        asker.panelOpened(sheetOpen: false, menu: menu, now: due.addingTimeInterval(60), busy: false)
        #expect(asker.showing)
        // Before it is due nobody looks at what the user is doing.
        var asked = false
        let early = DonationAsker(prompt: DonationPrompt(store: Preferences(), now: start), open: { _ in })
        early.panelOpened(sheetOpen: false, menu: menu, now: start, busy: { asked = true; return true }())
        #expect(!asked && !early.showing)
    }
}

/// What macOS and the SMC answer, in order, and the calls made.
private actor FakeSystem {
    var calls: [String] = []
    var states: [ServiceState]
    var registers: [String?]
    var reading = FanHandback.Reading(modes: [0, 0], ftst: 0)

    init(states: [ServiceState], registers: [String?] = [nil]) { (self.states, self.registers) = (states, registers) }

    /// What macOS answers to unregister; nil when it goes through.
    var refusal: String?

    func hold() { reading = FanHandback.Reading(modes: [1, 0], ftst: 0) }
    func set(_ reading: FanHandback.Reading) { self.reading = reading }
    func refuse(_ answer: String) { refusal = answer }
    func state() -> ServiceState {
        calls.append("state")
        return states.count > 1 ? states.removeFirst() : states[0]
    }
    func unregister() -> String? {
        calls.append("unregister")
        return refusal
    }
    func register() -> String? {
        calls.append("register")
        return registers.count > 1 ? registers.removeFirst() : registers[0]
    }
    func handback() -> FanHandback.Reading {
        calls.append("handback")
        return reading
    }
    func pause(_ duration: Duration) { calls.append("pause \(duration.components.seconds)") }

    nonisolated var system: ServiceReinstall.System {
        ServiceReinstall.System(
            state: { await self.state() }, unregister: { await self.unregister() }, register: { await self.register() },
            handback: { await self.handback() }, pause: { await self.pause($0) })
    }
}

struct ServiceUpdateTests {
    @Test func automaticUpdateDefersIfConditionsChangeBeforeUnregister() async {
        let fake = FakeSystem(states: [.enabled])
        #expect(await ServiceReinstall.run(fake.system, running: true, canBegin: { false }) == .skipped)
        #expect(await fake.calls == ["state"])
        #expect(await ServiceReinstall.run(fake.system, running: true, canBegin: { true }) == .registered)
        #expect(await fake.calls == ["state", "state", "unregister", "handback", "register", "state"])
    }

    @Test func `update takes the service out and waits for the fans and registers the one in the app`() async {
        let fake = FakeSystem(states: [.enabled, .enabled])
        #expect(await ServiceReinstall.run(fake.system, running: true) == .registered)
        #expect(await fake.calls == ["state", "unregister", "handback", "register", "state"])
        // Repair, with no fancurve running: no fans to wait for.
        let stopped = FakeSystem(states: [.enabled, .needsApproval])
        #expect(await ServiceReinstall.run(stopped.system, running: false) == .registered)
        #expect(await stopped.calls == ["state", "unregister", "register", "state"])
    }

    @Test func failedHandbackIsReportedWhileTheReplacementAwaitsApproval() async {
        let fake = FakeSystem(states: [.enabled, .needsApproval])
        await fake.hold()
        let reading = await fake.reading
        #expect(await ServiceReinstall.run(fake.system, running: true) == .failed(nil, held: reading, state: .needsApproval))
    }

    // (review 10) Update and Repair judge the reading as Remove does, (review 13) only on proof (`FanHandback.provenBack`):
    // a Mac without fans is back with macOS, Ftst read or not; every fan on automatic with an Ftst that fails to read
    // (-2) is not, since that is never proof of 0
    @Test func `a reinstall judges the fans back as remove does`() async {
        let fanless = FanHandback.Reading(modes: [], ftst: -2)
        let approval = FakeSystem(states: [.enabled, .needsApproval])
        await approval.set(fanless)
        #expect(await ServiceReinstall.run(approval.system, running: true) == .registered)
        let refused = FakeSystem(states: [.enabled, .notInstalled], registers: ["refused"])
        await refused.set(fanless)
        #expect(await ServiceReinstall.run(refused.system, running: true) == .failed("refused", held: nil, state: .notInstalled))
        let unread = FanHandback.Reading(modes: [0, 3], ftst: -2)
        let waiting = FakeSystem(states: [.enabled, .needsApproval])
        await waiting.set(unread)
        #expect(await ServiceReinstall.run(waiting.system, running: true) == .failed(nil, held: unread, state: .needsApproval))
        let notRegistered = FakeSystem(states: [.enabled, .notInstalled], registers: ["refused"])
        await notRegistered.set(unread)
        #expect(await ServiceReinstall.run(notRegistered.system, running: true) == .failed("refused", held: unread, state: .notInstalled))
        // every fan macOS's for now with Ftst stuck at 1 is not: nobody will clear it
        let stuck = FakeSystem(states: [.enabled, .needsApproval])
        await stuck.set(FanHandback.Reading(modes: [3, 3], ftst: 1))
        #expect(await ServiceReinstall.run(stuck.system, running: true) == .failed(nil, held: FanHandback.Reading(modes: [3, 3], ftst: 1), state: .needsApproval))
    }

    // (review 8) Waiting for the approval is not macOS refusing to register: approving gives the fans to the new fancurve,
    // (review 9) so no restart is asked for, and no report offered
    @MainActor @Test func `a replacement awaiting approval with the fans not back says so and who has them`() {
        let held = FanHandback.Reading(modes: [0, 3], ftst: 1)
        let text = ServiceController.reinstallFailed(nil, held: held, notRemoved: false, state: .needsApproval)
        #expect(text == "The fan service waits for approval in Login Items: approving it gives the fans to the new fancurve. "
            + "macOS can’t take the fans back right now: something holds them.")
        #expect(!text.contains("did not register") && !text.contains("Restart"))
        #expect(!ServiceModel.make(state: .needsApproval, running: false, problem: text, report: false).report)
        #expect(ServiceModel.make(state: .notInstalled, running: false, problem: "macOS did not register the fan service.").report)
    }

    @Test func `an update whose unregister fails while fancurve still has the fans is a failure and never registered`() async {
        // The old service stays registered and running, so register fails too and the status still reads enabled.
        let fake = FakeSystem(states: [.enabled], registers: ["already registered"])
        await fake.hold()
        await fake.refuse("not permitted")
        let outcome = await ServiceReinstall.run(fake.system, running: true)
        #expect(outcome != .registered)
        #expect(outcome == .failed("not permitted", held: nil, notRemoved: true, state: .enabled))
        // Register is still tried: had the old fancurve gone after all, the fans would need the new one.
        #expect(await fake.calls == ["state", "unregister", "handback", "register", "state", "state"])
        // The same refusal with the fans back with macOS, or with no fancurve running, is a service launchd had lost.
        let lost = FakeSystem(states: [.enabled])
        await lost.refuse("not found")
        #expect(await ServiceReinstall.run(lost.system, running: true) == .registered)
        #expect(await ServiceReinstall.run(lost.system, running: false) == .registered)
    }

    // (review 14) A refused unregister with the fans only unproven (every fan on automatic, Ftst unread) is never said to
    // still have them: Settings says who has the fans, and the log that they were not confirmed back
    @MainActor @Test func `a refused update with the fans only unproven says who has them, not that the old service has them`() async {
        let unread = FanHandback.Reading(modes: [0, 0], ftst: -2)
        let fake = FakeSystem(states: [.enabled], registers: ["already registered"])
        await fake.set(unread)
        await fake.refuse("not permitted")
        let outcome = await ServiceReinstall.run(fake.system, running: true)
        #expect(outcome == .failed("not permitted", held: unread, notRemoved: true, state: .enabled))
        #expect(ServiceLog.name(outcome) == "failed, the old service refused to go, the fans were not confirmed back with macOS")
        #expect(ServiceController.reinstallFailed("not permitted", held: unread, notRemoved: true, state: .enabled)
            == "Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts. macOS did not remove the fan service: not permitted")
        // A fan in manual, or Ftst set: the old service still has them
        for held in [FanHandback.Reading(modes: [1, 0], ftst: 0), .init(modes: [0, 0], ftst: 1), .init(modes: [3, 3], ftst: 1)] {
            let refused = FakeSystem(states: [.enabled], registers: ["already registered"])
            await refused.set(held)
            await refused.refuse("not permitted")
            let still = await ServiceReinstall.run(refused.system, running: true)
            #expect(still == .failed("not permitted", held: nil, notRemoved: true, state: .enabled))
            #expect(ServiceLog.name(still) == "failed, the old service refused to go and still has the fans")
        }
    }

    @Test func `a service the app did not register or macOS has not allowed is left alone`() async {
        for state in [ServiceState.legacy, .unavailable, .notInstalled, .needsApproval] {
            let fake = FakeSystem(states: [state])
            #expect(await ServiceReinstall.run(fake.system, running: true) == .skipped)
            #expect(await fake.calls == ["state"])
        }
    }

    @Test func `a register that fails is tried again after pauses for about 10 s and then reported`() async {
        let second = FakeSystem(states: [.enabled, .notInstalled, .enabled], registers: ["busy", nil])
        #expect(await ServiceReinstall.run(second.system, running: false) == .registered)
        #expect(await second.calls == ["state", "unregister", "register", "state", "pause 0", "unregister", "register", "state"])
        // As on 6/12: launchd still taking the old job down refuses twice, then the third try goes through.
        let launchd = FakeSystem(states: [.enabled, .notInstalled, .notInstalled, .enabled], registers: ["error 1", "error 1", nil])
        #expect(await ServiceReinstall.run(launchd.system, running: true) == .registered)
        #expect(await launchd.calls.filter { $0.hasPrefix("pause") } == ["pause 0", "pause 1"])
        // Waiting for the approval register throws too: the status counts, and nothing is tried again.
        let approval = FakeSystem(states: [.enabled, .needsApproval], registers: ["needs approval"])
        #expect(await ServiceReinstall.run(approval.system, running: false) == .registered)
        #expect(await approval.calls == ["state", "unregister", "register", "state", "state"])
        let never = FakeSystem(states: [.enabled, .notInstalled], registers: ["refused"])
        #expect(await ServiceReinstall.run(never.system, running: true) == .failed("refused", held: nil, state: .notInstalled))
        #expect(await never.calls.filter { $0 == "register" }.count == 1 + ServiceReinstall.retryPauses.count)
        #expect(await never.calls.filter { $0 == "unregister" }.count == 2)
        // Not registered and the fans not seen back with macOS: that is what gets said.
        let held = FakeSystem(states: [.enabled, .notInstalled], registers: ["refused"])
        await held.hold()
        #expect(await ServiceReinstall.run(held.system, running: true) == .failed("refused", held: FanHandback.Reading(modes: [1, 0], ftst: 0), state: .notInstalled))
    }

    @Test func `an older service the app installed updates by itself, with Repair only after a failure, and one from install sh shows the command`() {
        // One update, the app's: no Update button and nothing to set up while the new app puts its fancurve in.
        let pending = ServiceModel.make(state: .enabled, running: true, outdated: true)
        #expect(pending.title == "Update pending" && !pending.healthy && !pending.needsSetup)
        #expect(pending.buttons.map(\.action) == [.remove])
        let failed = ServiceModel.make(state: .enabled, running: true, outdated: true, problem: "macOS did not register the fan service.")
        #expect(failed.buttons.map(\.action) == [.repair, .remove] && failed.buttons.map(\.primary) == [true, false])
        #expect(failed.needsSetup && failed.report && failed.note == "macOS did not register the fan service.")
        for state in [ServiceState.legacy, .unavailable] {
            let source = ServiceModel.make(state: state, running: true, outdated: true)
            #expect(source.visible && source.buttons.isEmpty && !source.healthy, "\(state)")
            #expect(source.note.contains("sudo ./install.sh") && !source.note.contains("Remove") && !source.note.contains("Install…"), "\(state)")
        }
        // Up to date, or not running: as before, and a build without the service inside shows no section.
        #expect(ServiceModel.make(state: .legacy, running: true).healthy && !ServiceModel.make(state: .unavailable, running: true).visible)
        #expect(!ServiceModel.make(state: .unavailable, running: false, outdated: true).visible)
        #expect(ServiceModel.make(state: .enabled, running: true).buttons.map(\.action) == [.remove])
    }

    @Test func `a service that is registered and not running offers Repair`() {
        let repair = ServiceModel.make(state: .enabled, running: false, outdated: true)
        #expect(repair.title == "Installed, not running" && !repair.healthy)
        #expect(repair.buttons.map(\.action) == [.repair, .remove] && repair.note.contains("press Repair"))
        let updating = ServiceModel.make(state: .enabled, running: true, outdated: true, activity: .updating)
        #expect(updating.title == "Updating…" && updating.busy && !updating.needsSetup)
        #expect(ServiceModel.make(state: .enabled, running: false, activity: .repairing).title == "Repairing…")
        let failed = ServiceModel.make(state: .notInstalled, running: false, problem: "macOS did not register the fan service: refused")
        #expect(failed.report && failed.note.hasSuffix("refused") && failed.buttons.map(\.action) == [.install])
    }
}

struct SensorNameTests {
    @Test func `the chip family comes from the name of the chip`() {
        #expect(SensorNames.chip(brand: "Apple M1 Max") == .m1 && SensorNames.chip(brand: "Apple M3 Pro") == .m3)
        #expect(SensorNames.chip(brand: "Apple M4") == .m4 && SensorNames.chip(brand: "Apple M4 Pro") == .m4Large)
        #expect(SensorNames.chip(brand: "Apple M4 Max") == .m4Large && SensorNames.chip(brand: "Apple M6 Pro") == .m6)
        #expect(SensorNames.chip(brand: "Apple A18 Pro") == .a18Pro)
        #expect(SensorNames.chip(brand: "Intel(R) Core(TM) i9") == nil && SensorNames.chip(brand: "") == nil)
    }

    @Test func `the same key is another core on another chip and an unknown key has no name`() {
        #expect(SensorNames.name("Te05", chip: .m3)?.text == "CPU efficiency core 1")
        #expect(SensorNames.name("Tp09", chip: .m1)?.text == "CPU efficiency core 1")
        #expect(SensorNames.name("Tp09", chip: .m2)?.text == "CPU performance core 3")
        #expect(SensorNames.name("Tp09", chip: .m6)?.text == "CPU super core 3")
        #expect(SensorNames.name("Tf4E", chip: .m3)?.text == "CPU performance core 12")
        #expect(SensorNames.name("Tm02", chip: .m1)?.text == "Memory 1" && SensorNames.name("Tm2p", chip: .m4)?.text == "Memory proximity 3")
        // The plain M4 and the larger ones have their first two GPU sensors under other keys; the rest are the same.
        #expect(SensorNames.name("Tg0G", chip: .m4)?.text == "GPU 1" && SensorNames.name("Tg0G", chip: .m4Large) == nil)
        #expect(SensorNames.name("Tg1k", chip: .m4Large)?.text == "GPU 2" && SensorNames.name("Tg1k", chip: .m4) == nil)
        #expect(SensorNames.name("Tg0K", chip: .m4)?.text == "GPU 3" && SensorNames.name("Tg0k", chip: .m4Large)?.text == "GPU 8")
        #expect(SensorNames.name("TVD0", chip: .m4) == nil && SensorNames.name("Te05", chip: nil) == nil)
        #expect(SensorNames.name("Tp09", chip: .a18Pro) == nil && SensorNames.name("Tp0D", chip: .a18Pro)?.text == "CPU performance core 2")
    }
}
