import AppKit
import Foundation
import Testing
@testable import FanMonitor

@MainActor
private final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@MainActor
private func make(_ backend: FakeAwakeBackend, _ defaults: UserDefaults, _ clock: Clock) -> KeepAwake.Controller {
    KeepAwake.Controller(backend: backend, defaults: defaults, now: { clock.now })
}

private func fresh() -> UserDefaults {
    let name = "KeepAwakeTests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

struct KeepAwakeRulesTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func decide(
        _ reading: KeepAwake.Reading = .init(), _ options: KeepAwake.Options = .init(), choice: KeepAwake.Choice = .untilOff,
        expires: Date? = nil
    ) -> KeepAwake.Decision {
        KeepAwake.decide(choice: choice, expires: expires, now: now, reading: reading, options: options)
    }

    @Test func `off and an ended time hold nothing`() {
        #expect(decide(choice: .off).state == .off)
        #expect(decide(choice: .h1, expires: now.addingTimeInterval(-1)).state == .off)
        #expect(decide(choice: .h1, expires: now).state == .off)
        #expect(decide(choice: .h1, expires: now.addingTimeInterval(1)).state == .on)
        #expect(decide().state == .on)
    }

    @Test func `the battery floor pauses on battery and resumes on power`() {
        let low = KeepAwake.Reading(onBattery: true, percent: 20)
        #expect(decide(low).state == .paused(.battery) && !decide(low).system)
        #expect(decide(KeepAwake.Reading(onBattery: true, percent: 21)).state == .on)
        #expect(decide(KeepAwake.Reading(onBattery: false, percent: 5)).state == .on)
        #expect(decide(KeepAwake.Reading(onBattery: true, percent: nil)).state == .on)
        var options = KeepAwake.Options()
        options.floor = 50
        #expect(decide(KeepAwake.Reading(onBattery: true, percent: 50), options).state == .paused(.battery))
        options.floor = 0
        #expect(decide(KeepAwake.Reading(onBattery: true, percent: 1), options).state == .on)
    }

    @Test func `only while locked waits until the screen locks and drops the display`() {
        var options = KeepAwake.Options()
        options.onlyLocked = true
        options.display = true
        #expect(decide(KeepAwake.Reading(locked: false), options).state == .waiting)
        let locked = decide(KeepAwake.Reading(locked: true), options)
        #expect(locked.state == .on && !locked.display)
        options.onlyLocked = false
        #expect(decide(KeepAwake.Reading(locked: false), options).display)
        options.display = false
        #expect(!decide(KeepAwake.Reading(locked: false), options).display)
    }

    @Test func `another user on the screen pauses it unless the limit is off`() {
        let away = KeepAwake.Reading(onScreen: false)
        #expect(decide(away).state == .paused(.session))
        var options = KeepAwake.Options()
        options.userOnScreen = false
        #expect(decide(away, options).state == .on)
    }

    @Test func `the battery pause comes before waiting for the lock`() {
        var options = KeepAwake.Options()
        options.onlyLocked = true
        #expect(decide(KeepAwake.Reading(locked: false, onBattery: true, percent: 10), options).state == .paused(.battery))
    }
}

@MainActor
struct KeepAwakeControllerTests {
    @Test func `a duration holds the Mac and arms one timer and Turn Off lets go of everything`() {
        let backend = FakeAwakeBackend(), clock = Clock(), defaults = fresh()
        let awake = make(backend, defaults, clock)
        var told = 0
        awake.onChange = { told += 1 }
        awake.restore()
        #expect(backend.clean && awake.snapshot.state == .off)
        awake.choose(.h1)
        #expect(backend.observing && backend.held.system && !backend.held.display)
        #expect(backend.armed == clock.now.addingTimeInterval(3600) && awake.snapshot.state == .on)
        awake.set(.display(true))
        #expect(backend.held.display)
        awake.choose(.off)
        #expect(backend.clean && awake.snapshot == KeepAwake.Snapshot(options: awake.options))
        #expect(defaults.string(forKey: KeepAwake.Keys.choice) == "off" && defaults.object(forKey: KeepAwake.Keys.expires) == nil)
        #expect(told >= 4)
    }

    @Test func `the end of the time releases everything and forgets the choice`() {
        let backend = FakeAwakeBackend(), clock = Clock(), defaults = fresh()
        let awake = make(backend, defaults, clock)
        awake.choose(.m15)
        clock.now = clock.now.addingTimeInterval(15 * 60)
        backend.send()
        #expect(backend.clean && awake.choice == .off && awake.expires == nil)
        #expect(defaults.string(forKey: KeepAwake.Keys.choice) == "off" && defaults.object(forKey: KeepAwake.Keys.expires) == nil)
    }

    @Test func `an event moves it between on and paused and waiting and holds one assertion at a time`() {
        let backend = FakeAwakeBackend(), clock = Clock()
        let awake = make(backend, fresh(), clock)
        awake.choose(.untilOff)
        awake.set(.floor(30))
        backend.reading = KeepAwake.Reading(onBattery: true, percent: 30)
        backend.send()
        #expect(awake.snapshot.state == .paused(.battery) && !backend.held.system)
        backend.reading = KeepAwake.Reading(onBattery: false, percent: 30)
        backend.send()
        #expect(awake.snapshot.state == .on && backend.held.system)
        awake.set(.onlyLocked(true))
        #expect(awake.snapshot.state == .waiting && !backend.held.system)
        backend.reading = KeepAwake.Reading(locked: true)
        backend.send()
        #expect(awake.snapshot.state == .on && backend.taken.system == 3)
        awake.choose(.off)
        #expect(backend.clean)
    }

    @Test func `an event that changes nothing tells nobody`() {
        let backend = FakeAwakeBackend()
        let awake = make(backend, fresh(), Clock())
        awake.choose(.untilOff)
        var told = 0
        awake.onChange = { told += 1 }
        backend.reading = KeepAwake.Reading(onBattery: true, percent: 80)
        backend.send()
        backend.reading = KeepAwake.Reading(onBattery: true, percent: 79)
        backend.send()
        #expect(told == 0)
    }

    @Test func `observers exist only while it is on`() {
        let backend = FakeAwakeBackend()
        let awake = make(backend, fresh(), Clock())
        awake.restore()
        awake.set(.floor(10))
        #expect(!backend.observing && backend.starts == 0)
        for _ in 0..<5 {
            awake.choose(.h2)
            awake.choose(.untilOff)
            #expect(backend.observing)
            awake.choose(.off)
            #expect(backend.clean)
        }
        #expect(backend.starts == 5)
    }

    @Test func `Until I turn it off comes back after a restart with its limits`() {
        let backend = FakeAwakeBackend(), clock = Clock(), defaults = fresh()
        let first = make(backend, defaults, clock)
        first.choose(.untilOff)
        first.set(.display(true))
        first.set(.floor(50))
        first.set(.userOnScreen(false))
        first.shutdown()
        #expect(backend.clean)
        clock.now = clock.now.addingTimeInterval(86_400 * 3)
        let again = FakeAwakeBackend()
        let second = make(again, defaults, clock)
        second.restore()
        #expect(second.choice == .untilOff && again.held.system && again.held.display)
        #expect(second.options.floor == 50 && !second.options.userOnScreen)
        // The limits apply to what comes back: on battery at 50% or less it is paused.
        again.reading = KeepAwake.Reading(onBattery: true, percent: 45)
        again.send()
        #expect(second.snapshot.state == .paused(.battery) && !again.held.system)
    }

    @Test func `a duration comes back for what is left and an ended one stays off`() {
        let backend = FakeAwakeBackend(), clock = Clock(), defaults = fresh()
        make(backend, defaults, clock).choose(.h2)
        clock.now = clock.now.addingTimeInterval(3600)
        let again = FakeAwakeBackend()
        let left = make(again, defaults, clock)
        left.restore()
        #expect(left.choice == .h2 && left.expires == clock.now.addingTimeInterval(3600) && again.held.system)
        #expect(again.armed == left.expires)
        clock.now = clock.now.addingTimeInterval(3601)
        let late = FakeAwakeBackend()
        let ended = make(late, defaults, clock)
        ended.restore()
        #expect(ended.choice == .off && late.clean)
        #expect(defaults.string(forKey: KeepAwake.Keys.choice) == "off")
    }

    @Test func `a clock set back does not lengthen a restored duration`() {
        let backend = FakeAwakeBackend(), clock = Clock(), defaults = fresh()
        make(backend, defaults, clock).choose(.m15)
        clock.now = clock.now.addingTimeInterval(-86_400)
        let again = FakeAwakeBackend()
        let awake = make(again, defaults, clock)
        awake.restore()
        #expect(awake.expires == clock.now.addingTimeInterval(15 * 60))
        #expect(defaults.double(forKey: KeepAwake.Keys.expires) == awake.expires?.timeIntervalSince1970)
    }

    @Test func `quitting releases everything and keeps the choice for the next launch`() {
        let backend = FakeAwakeBackend(), defaults = fresh()
        let awake = make(backend, defaults, Clock())
        awake.choose(.untilOff)
        awake.set(.display(true))
        awake.shutdown()
        #expect(backend.clean)
        #expect(defaults.string(forKey: KeepAwake.Keys.choice) == "untilOff")
    }

    @Test func `wrong saved values fall back to the defaults`() {
        let defaults = fresh()
        defaults.set("forever", forKey: KeepAwake.Keys.choice)
        defaults.set(37, forKey: KeepAwake.Keys.floor)
        let backend = FakeAwakeBackend()
        let awake = make(backend, defaults, Clock())
        awake.restore()
        #expect(awake.choice == .off && backend.clean)
        #expect(awake.options == KeepAwake.Options() && awake.options.floor == 20 && awake.options.userOnScreen)
        awake.set(.floor(33))
        #expect(awake.options.floor == 20)
    }

    @Test func `a desktop has no battery rows and its caption has no battery words`() {
        let backend = FakeAwakeBackend()
        backend.hasBattery = false
        let awake = make(backend, fresh(), Clock())
        awake.choose(.untilOff)
        let snapshot = awake.snapshot
        #expect(!snapshot.hasBattery)
        let text = KeepAwake.Words.caption(snapshot)
        #expect(!text.contains("battery") && !text.contains("lid") && text.contains("The display can turn off."))
        var laptop = snapshot
        laptop.hasBattery = true
        #expect(KeepAwake.Words.caption(laptop).contains("It uses more battery.") && !KeepAwake.Words.caption(laptop).contains("%"))
    }
}

struct KeepAwakeWordsTests {
    private var utc: Calendar { Samples.utc }

    @Test func `the sentences follow the design`() {
        let until = Date(timeIntervalSince1970: 1_800_000_000 + 3600)
        let time = Format.time(until, utc)
        var on = KeepAwake.Snapshot(choice: .h1, state: .on, expires: until)
        #expect(KeepAwake.Words.holding(on, utc) == "Keeping the Mac awake until \(time)")
        #expect(KeepAwake.Words.caption(on, utc)
            == "Until \(time), only while you’re the user on screen. The display can turn off. With the lid closed, it sleeps. It uses more battery.")
        on.options.display = true
        #expect(KeepAwake.Words.caption(on, utc).hasSuffix("The display stays on, so on battery it drains faster. With the lid closed, it sleeps."))
        on.choice = .untilOff
        on.expires = nil
        on.options.userOnScreen = false
        on.options.display = false
        #expect(KeepAwake.Words.holding(on, utc) == "Keeping the Mac awake")
        #expect(KeepAwake.Words.caption(on, utc).hasPrefix("The display can turn off."))
        let paused = KeepAwake.Snapshot(choice: .h1, state: .paused(.battery), expires: until)
        #expect(KeepAwake.Words.paused(floor: 20) == "Keep awake paused: battery at 20% or less")
        #expect(KeepAwake.Words.caption(paused, utc) == "It goes on again on power, until \(time).")
        #expect(KeepAwake.Words.caption(KeepAwake.Snapshot(), utc) == "The Mac sleeps as usual, as set in System Settings › Battery.")
        #expect(KeepAwake.Words.floor(0) == "Off" && KeepAwake.Words.floor(10) == "10%")
    }

    @Test func `the battery reading comes from the internal battery only`() {
        let battery: [String: Any] = [
            "Type": "InternalBattery", "Power Source State": "Battery Power", "Current Capacity": 41, "Max Capacity": 100]
        let power = KeepAwake.Power.parse([["Type": "UPS"], battery])
        #expect(power == KeepAwake.Power(hasBattery: true, onBattery: true, percent: 41))
        var plugged = battery
        plugged["Power Source State"] = "AC Power"
        #expect(KeepAwake.Power.parse([plugged]).onBattery == false)
        #expect(KeepAwake.Power.parse([["Type": "UPS"]]) == KeepAwake.Power())
        #expect(KeepAwake.Power.parse([]).hasBattery == false)
    }
}

struct KeepAwakeShownTests {
    private func model(_ awake: KeepAwake.Snapshot, _ changes: [String: Any] = [:]) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2(changes)), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now,
            calendar: Samples.utc, awake: awake)
    }

    @Test func `the cup comes after the hand or the tortoise and before the call badge`() {
        var state = MenuBarState(text: "63°", tone: .plain, warning: false, accessibilityLabel: "")
        #expect(MenuBarLabel.signs(state).isEmpty)
        state.keepAwake = true
        #expect(MenuBarLabel.signs(state) == [.cup])
        state.hand = true
        state.badge = true
        #expect(MenuBarLabel.signs(state) == [.hand, .cup, .badge])
        state.quiet = true
        #expect(MenuBarLabel.signs(state) == [.quiet, .cup, .badge])
        state.warning = true
        #expect(MenuBarLabel.signs(state) == [.warning])
    }

    @MainActor @Test func `the cup is drawn and a change of the cup redraws the item`() {
        var state = MenuBarState(text: "63°", tone: .plain, warning: false, accessibilityLabel: "a")
        let title = MenuBarLabel.title(state, dark: false, plain: .black)
        #expect(MenuBarLabel.image(state, title: title) == nil)
        var cup = state
        cup.keepAwake = true
        #expect(MenuBarLabel.image(cup, title: title) != nil)
        #expect(MenuBarLabel.change(from: (state, false), to: cup, dark: false) == .redraw)
        state.accessibilityLabel = "b"
        #expect(MenuBarLabel.change(from: (cup, false), to: cup, dark: false) == .none)
    }

    @Test func `only holding shows the cup and says so to VoiceOver and the tooltip`() {
        let until = Samples.now.addingTimeInterval(3600)
        let on = model(KeepAwake.Snapshot(choice: .h1, state: .on, expires: until))
        #expect(on.menu.keepAwake && on.menu.accessibilityLabel.hasSuffix(". Keeping the Mac awake until \(Format.time(until, Samples.utc))"))
        let untilOff = model(KeepAwake.Snapshot(choice: .untilOff, state: .on))
        #expect(untilOff.menu.accessibilityLabel.hasSuffix(". Keeping the Mac awake"))
        for state: KeepAwake.State in [.off, .waiting, .paused(.battery), .paused(.session)] {
            let other = model(KeepAwake.Snapshot(choice: .h1, state: state, expires: until))
            #expect(!other.menu.keepAwake && !other.menu.accessibilityLabel.contains("Keeping the Mac awake"))
        }
        // The triangle wins, and the label still says it.
        let down = PanelModel.make(
            status: nil, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now,
            awake: KeepAwake.Snapshot(choice: .untilOff, state: .on))
        #expect(down.menu.warning && down.menu.accessibilityLabel.hasSuffix("Keeping the Mac awake") && MenuBarLabel.signs(down.menu) == [.warning])
    }

    @Test func `the line under the card says a fan that stands still first then Keep awake then the hot rule`() {
        let until = Samples.now.addingTimeInterval(60)
        #expect(model(KeepAwake.Snapshot()).statusLine == .holdingHot)
        #expect(model(KeepAwake.Snapshot(choice: .h1, state: .on, expires: until)).statusLine == .keepAwakeOn(until: until))
        #expect(model(KeepAwake.Snapshot(choice: .untilOff, state: .on)).statusLine == .keepAwakeOn(until: nil))
        #expect(model(KeepAwake.Snapshot(choice: .untilOff, state: .waiting)).statusLine == .keepAwakeWaiting)
        var paused = KeepAwake.Snapshot(choice: .untilOff, state: .paused(.battery))
        paused.options.floor = 30
        #expect(model(paused).statusLine == .keepAwakePaused(floor: 30))
        #expect(model(KeepAwake.Snapshot(choice: .untilOff, state: .paused(.session))).statusLine == .holdingHot)
        var still = model(KeepAwake.Snapshot(choice: .untilOff, state: .on))
        still.notTurning = "Fan 2 isn’t turning: fancurve asks for 5,000 rpm"
        #expect(still.statusLine == .fanNotTurning("Fan 2 isn’t turning: fancurve asks for 5,000 rpm"))
    }

    @Test func `the app's own assertions do not count as a display held by someone else`() {
        let own = getpid()
        let display: [String: Any] = ["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 1]
        let system: [String: Any] = ["AssertType": "PreventUserIdleSystemSleep", "AssertLevel": 1]
        #expect(!UserBusy.displayHeld(byProcess: [own: [display, system]], except: own))
        #expect(UserBusy.displayHeld(byProcess: [own: [display], 4242: [display]], except: own))
        #expect(UserBusy.displayHeld(byProcess: [4242: [["AssertType": "NoDisplaySleepAssertion", "AssertLevel": 255]]], except: own))
        #expect(!UserBusy.displayHeld(byProcess: [4242: [["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 0], system]], except: own))
    }

    @MainActor @Test func `the real backend starts and stops its observers without taking an assertion`() {
        let backend = KeepAwake.LiveBackend()
        for _ in 0..<20 {
            backend.start {}
            #expect(backend.handles.observing == 4 && backend.handles.assertionsHeld == 0)
            backend.arm(at: Date.now.addingTimeInterval(60))
            backend.stop()
            backend.arm(at: nil)
            #expect(backend.handles.observing == 0)
        }
        let reading = backend.read()
        #expect(reading.percent.map { (0...100).contains($0) } ?? true)
    }

    @MainActor @Test func `a lock notification only asks for a new reading and stops with the backend`() {
        let backend = KeepAwake.LiveBackend()
        var told = 0
        backend.start { told += 1 }
        #expect(backend.handles.listener != nil)
        backend.handles.listener?.locked(Notification(name: Notification.Name("com.apple.screenIsLocked")))
        #expect(told == 1)
        backend.stop()
        #expect(backend.handles.listener == nil && backend.handles.observing == 0)
    }
}
