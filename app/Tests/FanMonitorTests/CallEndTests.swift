import Foundation
import Testing
@testable import FanMonitor

private let chrome = MicrophoneUse(app: "Google Chrome")
private let lease = CallQuiet.Effect.send("quiet 150")
private let off = CallQuiet.Effect.send("quiet off")
private let shortLease = CallQuiet.Effect.send("quiet 30")

/// A machine that asked at second 0 and got `quiet` as the answer.
private func quiet() -> CallQuiet {
    var machine = CallQuiet()
    _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
    _ = machine.answer(quiet: true, now: 0)
    return machine
}

/// A quiet call whose microphone went free at second 30 and whose end was asked at 45.
private func confirming() -> CallQuiet {
    var machine = quiet()
    _ = machine.step(use: nil, setting: .ask, available: true, now: 30)
    _ = machine.step(use: nil, setting: .ask, available: true, now: 45)
    return machine
}

/// (8 Dec) The question when a call seems over: Stay Quiet, Back to Normal, or back to normal by itself after 10 s.
struct CallEndTests {
    @Test func `Stay Quiet keeps the quiet renewed until it is turned off`() {
        var machine = confirming()
        #expect(machine.answerEnd(stay: true, now: 47) == [.withdraw, lease])
        #expect(machine.phase == .held && machine.confirmUntil == nil)
        // The microphone stays free and nothing ends it: the lease goes on once a minute.
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 100).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 107) == [lease])
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 5000) == [lease])
        #expect(machine.endNow() == [off])
        #expect(machine.phase == .idle)
        #expect(machine.answerEnd(stay: true, now: 5001).isEmpty)
    }

    @Test func `Back to Normal ends the quiet at once`() {
        var machine = confirming()
        #expect(machine.answerEnd(stay: false, now: 48) == [.withdraw, off])
        #expect(machine.phase == .idle && !machine.isQuiet)
        // The next call is a new one.
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 50) == [.ask(app: "Google Chrome")])
    }

    @Test func `no answer in ten seconds goes back to normal`() {
        var machine = confirming()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 54.9).isEmpty)
        #expect(machine.phase == .confirming)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 55) == [.withdraw, off])
        #expect(machine.phase == .idle)
    }

    @Test func `the microphone busy again withdraws the question and the call stays quiet`() {
        var machine = confirming()
        // The short lease of the question gives way to the normal one at once, not at the next minute.
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 50) == [.withdraw, lease])
        #expect(machine.phase == .quiet && machine.confirmUntil == nil)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 60).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 110) == [lease])
        // An unreadable microphone keeps the call going too.
        var unknown = confirming()
        #expect(unknown.step(use: nil, unknown: true, setting: .ask, available: true, now: 50) == [.withdraw, lease])
        #expect(unknown.phase == .quiet)
    }

    @Test func `the microphone busy again after the ten seconds is a new call`() {
        // No step between the question and the microphone coming back: the question had run out.
        var machine = confirming()
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 60) == [.withdraw, off, .ask(app: "Google Chrome")])
        #expect(machine.phase == .asking)
    }

    @Test func `End Now and During calls Off take the question back and end the quiet`() {
        var ended = confirming()
        #expect(ended.endNow() == [.withdraw, off])
        #expect(ended.phase == .idle)
        var off = confirming()
        #expect(off.step(use: nil, setting: .off, available: true, now: 46) == [.withdraw, .send("quiet off")])
        #expect(off.phase == .idle)
    }

    @Test func `a question no step was there to ask ends the quiet without asking`() {
        // The Mac slept through the grace and the question's time.
        var machine = quiet()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 30).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 600) == [off])
        #expect(machine.phase == .idle)
    }

    @MainActor @Test func `the question takes a short lease and every way out of it goes back to the normal one`() {
        var machine = quiet()
        _ = machine.step(use: nil, setting: .ask, available: true, now: 30)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 45) == [.confirm, shortLease])
        // A crash now ends quiet within the short lease; the question's own 10 s fit inside it with room for a late tick.
        #expect(Double(CallQuiet.confirmLease) >= CallQuiet.confirmFor + 3 * CallController.refreshEvery)
        #expect((30...600).contains(CallQuiet.confirmLease) && CallQuiet.confirmLease < CallQuiet.lease)
        var stay = machine
        #expect(stay.answerEnd(stay: true, now: 46) == [.withdraw, lease])
        var back = machine
        #expect(back.step(use: chrome, setting: .ask, available: true, now: 47) == [.withdraw, lease])
        var late = machine
        #expect(late.step(use: nil, setting: .ask, available: true, now: 55) == [.withdraw, off])
    }

    @Test func `a lease a sleep outlasted ends the quiet instead of asking about the end of the call`() {
        // Quiet at 0, renewed at 60 (lease until 210); the lid closes at 70 and the Mac wakes at 3600 with the microphone free.
        func slept(available: Bool = true) -> CallQuiet {
            var machine = quiet()
            _ = machine.step(use: chrome, setting: .ask, available: true, now: 60)
            _ = machine.step(use: chrome, setting: .ask, available: true, now: 70)
            #expect(machine.step(use: nil, setting: .ask, available: available, now: 3600).isEmpty)
            return machine
        }
        var machine = slept()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 3615) == [off])
        #expect(machine.phase == .idle && machine.reason == .leaseOver)
        // With the lease still running the question is asked as before.
        var awake = quiet()
        _ = awake.step(use: chrome, setting: .ask, available: true, now: 60)
        _ = awake.step(use: nil, setting: .ask, available: true, now: 70)
        #expect(awake.step(use: nil, setting: .ask, available: true, now: 85) == [.confirm, shortLease])
        // Without fancurve there is nothing to ask about either.
        var gone = quiet()
        _ = gone.step(use: nil, setting: .ask, available: false, now: 30)
        #expect(gone.step(use: nil, setting: .ask, available: false, now: 45) == [off] && gone.phase == .idle && gone.reason == .serviceGone)
    }

    @Test func `a quiet fancurve no longer reports ends instead of asking about the end of the call`() {
        // A daemon restart or a Repair mid-call: fancurve has dropped the quiet, and asking would start a new one.
        var machine = quiet()
        _ = machine.step(use: nil, setting: .ask, available: true, reported: false, now: 30)
        #expect(machine.step(use: nil, setting: .ask, available: true, reported: false, now: 45) == [off])
        #expect(machine.phase == .idle && machine.reason == .notReported)
        // Reported, the question is asked as before; a busy microphone is no end whatever fancurve says.
        var asked = quiet()
        _ = asked.step(use: nil, setting: .ask, available: true, reported: true, now: 30)
        #expect(asked.step(use: nil, setting: .ask, available: true, reported: true, now: 45) == [.confirm, shortLease])
        var busy = quiet()
        #expect(busy.step(use: chrome, setting: .ask, available: true, reported: false, now: 45).isEmpty && busy.phase == .quiet)
    }

    @MainActor
    @Test func `the controller keeps what fancurve reported and ends the quiet without asking`() {
        final class Detector: CallDetecting {
            var onChange: (@MainActor (MicrophoneReading) -> Void)?
            func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) { self.onChange = onChange; onChange(.free) }
            func refresh() {}
        }
        final class Box: @unchecked Sendable { var now: TimeInterval = 0; var sent: [CallQuiet.Effect] = [] }
        let box = Box()
        let detector = Detector()
        let controller = CallController(detector: detector, setting: .always, clock: { box.now }, sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
                                        perform: { box.sent.append($0) })
        controller.start()
        controller.tick(available: true, reported: true)
        detector.onChange?(.use(chrome))
        #expect(box.sent == [lease])
        box.now = 30
        detector.onChange?(.free)
        controller.tick(available: true, reported: false)
        box.now = 45
        controller.tick(available: true, reported: false)
        #expect(box.sent == [lease, off] && controller.machine.phase == .idle)
    }

    @Test func `a question that runs out as a new call starts quiet renews instead of ending and starting`() {
        var machine = confirming()
        #expect(machine.step(use: chrome, setting: .always, available: true, now: 60) == [.withdraw, lease])
        #expect(machine.phase == .quiet && machine.confirmUntil == nil)
        // Ask: the question ran out, the call before is over, and the new call is asked about.
        var ask = confirming()
        #expect(ask.step(use: chrome, setting: .ask, available: true, now: 60) == [.withdraw, off, .ask(app: "Google Chrome")])
        #expect(machine.reason == .newCall)
        // Without fancurve nothing is renewed.
        var gone = confirming()
        #expect(gone.step(use: chrome, setting: .always, available: false, now: 60) == [.withdraw, off])
        #expect(gone.reason == .noAnswer)
        // The microphone back within the question's time is the same call.
        var same = confirming()
        _ = same.step(use: chrome, setting: .always, available: true, now: 50)
        #expect(same.reason == .sameCall)
    }

    @Test func `the step is due at the end of the grace and at the end of the question`() {
        var machine = quiet()
        #expect(machine.deadline == nil)
        _ = machine.step(use: nil, setting: .ask, available: true, now: 30)
        #expect(machine.deadline == 45)
        _ = machine.step(use: nil, setting: .ask, available: true, now: 45)
        #expect(machine.deadline == 55)
        _ = machine.answerEnd(stay: true, now: 46)
        #expect(machine.deadline == nil)
    }

    @Test func `the end card counts down and its buttons are Stay Quiet and Back to Normal`() {
        let card = CallCard(app: "Google Chrome", endsIn: 7)
        #expect(card.title == "The call seems over")
        #expect(card.detail == "Fans and energy mode go back to normal in 7 s.")
        #expect(card.primary == "Stay Quiet" && card.secondary == "Back to Normal")
        let start = CallCard(app: "Google Chrome")
        #expect(start.detail == "Quiet the fans until the call ends?" && start.primary == "Quiet Fans" && start.secondary == "Not Now")
    }
}

/// (8 Dec) A free spell counts from when the microphone went free, even when no tick fell inside it.
struct CallPauseTests {
    @Test func `a quiet call that a sleep outlasted goes on with one renewal when the next call starts quiet`() {
        // Always: no end followed by a start, which would give High Power back for a moment.
        var always = CallQuiet()
        _ = always.step(use: chrome, setting: .always, available: true, now: 0)
        _ = always.step(use: nil, setting: .always, available: true, now: 30)
        #expect(always.step(use: chrome, setting: .always, available: true, now: 3600) == [lease])
        #expect(always.phase == .quiet && always.step(use: nil, setting: .always, available: true, now: 3630).isEmpty)
        // Ask: the new call is asked about, after the end.
        var ask = quiet()
        _ = ask.step(use: nil, setting: .ask, available: true, now: 30)
        #expect(ask.step(use: chrome, setting: .ask, available: true, now: 3600) == [off, .ask(app: "Google Chrome")])
    }

    @Test func `a pause no tick saw ends a declined call and the next one asks`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        _ = machine.answer(quiet: false, now: 1)
        // The microphone goes free at 100 and is back at 117, with no tick in between.
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 100).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 117) == [.ask(app: "Google Chrome")])
        #expect(machine.phase == .asking)
    }

    @Test func `a pause shorter than the grace is still the same call`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        _ = machine.answer(quiet: false, now: 1)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 100).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 114).isEmpty)
        #expect(machine.phase == .declined)
    }

    @Test func `an unanswered question is asked again after a pause no tick saw`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 10).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 26) == [.withdraw, .ask(app: "Google Chrome")])
    }

    @Test func `a quiet call stays quiet over a pause inside the question's time`() {
        var machine = quiet()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 30).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 47) == [])
        #expect(machine.phase == .quiet)
    }
}

/// (8 Dec) Quiet Fans, the switch under By hand: on and off at any time, with or without a call.
struct QuietFansTests {
    @Test func `after End Now Quiet Fans quiets the call again and it ends with the call`() {
        var machine = quiet()
        _ = machine.endNow()
        #expect(machine.phase == .declined)
        #expect(machine.quietNow(use: chrome, setting: .ask, available: true, now: 10) == [lease])
        #expect(machine.phase == .quiet && machine.app == "Google Chrome")
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 70) == [lease])
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 80).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 95) == [.confirm, .send("quiet 30")])
    }

    @Test func `after Not Now Quiet Fans quiets the call`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        _ = machine.answer(quiet: false, now: 1)
        #expect(machine.quietNow(use: chrome, setting: .ask, available: true, now: 5) == [lease])
        #expect(machine.phase == .quiet)
    }

    @Test func `Quiet Fans answers an open question`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(machine.quietNow(use: chrome, setting: .ask, available: true, now: 2) == [.withdraw, lease])
        #expect(machine.phase == .quiet)
    }

    @Test func `without a call Quiet Fans holds until it is turned off`() {
        var machine = CallQuiet()
        #expect(machine.quietNow(use: nil, setting: .ask, available: true, now: 0) == [lease])
        #expect(machine.phase == .held && machine.isQuiet)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 59).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 60) == [lease])
        // A call that comes and goes changes nothing.
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 70).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 80).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 200) == [lease])
        #expect(machine.phase == .held)
        // Off with the microphone free: the next call is a new one.
        #expect(machine.endNow() == [off])
        #expect(machine.phase == .idle)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 201) == [.ask(app: "Google Chrome")])
    }

    @Test func `turning Quiet Fans off during a call leaves that call alone`() {
        var machine = CallQuiet()
        _ = machine.quietNow(use: nil, setting: .ask, available: true, now: 0)
        _ = machine.step(use: chrome, setting: .always, available: true, now: 10)
        #expect(machine.endNow() == [off])
        #expect(machine.phase == .declined)
        #expect(machine.step(use: chrome, setting: .always, available: true, now: 20).isEmpty)
    }

    @Test func `During calls Off does not end a quiet turned on by hand`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        _ = machine.answer(quiet: false, now: 1)
        _ = machine.quietNow(use: chrome, setting: .ask, available: true, now: 5)
        #expect(machine.phase == .quiet)
        #expect(machine.step(use: chrome, setting: .off, available: true, now: 10).isEmpty && machine.phase == .quiet)
        // The call ends all the same; Off does not end the question either, only its time does.
        _ = machine.step(use: nil, setting: .off, available: true, now: 20)
        #expect(machine.step(use: nil, setting: .off, available: true, now: 35) == [.confirm, shortLease])
        #expect(machine.step(use: nil, setting: .off, available: true, now: 36).isEmpty && machine.phase == .confirming)
        #expect(machine.step(use: nil, setting: .off, available: true, now: 45) == [.withdraw, off])
        // A quiet started for the call does end with Off.
        var forCall = quiet()
        #expect(forCall.step(use: chrome, setting: .off, available: true, now: 10) == [off] && forCall.phase == .idle)
    }

    @Test func `with During calls Off Quiet Fans holds until it is turned off`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .off, available: true, now: 0)
        #expect(machine.quietNow(use: chrome, setting: .off, available: true, now: 1) == [lease])
        #expect(machine.phase == .held)
        #expect(machine.step(use: chrome, setting: .off, available: true, now: 30).isEmpty)
        #expect(machine.phase == .held)
    }

    @Test func `Quiet Fans does nothing without fancurve or when already quiet`() {
        var none = CallQuiet()
        #expect(none.quietNow(use: chrome, setting: .ask, available: false, now: 0).isEmpty && none.phase == .idle)
        var machine = quiet()
        #expect(machine.quietNow(use: chrome, setting: .ask, available: true, now: 5).isEmpty)
        var asking = confirming()
        #expect(asking.quietNow(use: nil, setting: .ask, available: true, now: 46).isEmpty && asking.phase == .confirming)
    }

    private func panel(_ status: [String: Any], phase: CallQuiet.Phase = .idle) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2(status)), smc: Samples.smc(manual: false, rpm: 1400), fallbackCurve: .standard,
            now: Samples.now, quiet: phase)
    }

    private let quietStatus: [String: Any] = [
        "quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "curve_level": 3, "target_rpm": 0,
    ]

    @Test func `the switch is off and ready with no call and on during a call's quiet`() {
        let calm = panel([:])
        #expect(!calm.quiet.on && calm.quiet.enabled)
        let call = panel(quietStatus, phase: .quiet)
        #expect(call.quiet.on && call.card.title == "Quiet for your call" && call.card.button == "End Now")
        // Asked a moment ago, before fancurve shows it; and held by fancurve from before a restart of the app.
        #expect(panel([:], phase: .quiet).quiet.on && panel(quietStatus).quiet.on)
        #expect(panel(quietStatus, phase: .confirming).quiet.on)
    }

    @Test func `held quiet says it lasts until Quiet Fans is turned off`() {
        let held = panel(quietStatus, phase: .held)
        #expect(held.quiet.on)
        #expect(held.card.title == "Fans kept quiet")
        #expect(held.card.detail == "Fans with Apple until you turn Quiet Fans off. Energy mode Automatic, or Low Power if the chip gets hot. Max cooling still applies.")
        #expect(held.card.action == .endQuiet)
        let manual = panel(quietStatus.merging(["manual": ["active": true, "percent": 60, "until": NSNull()]]) { $1 }, phase: .held)
        #expect(manual.card.detail.hasSuffix(" Manual resumes afterwards."))
    }

    @Test func `the switch waits for a fancurve that knows quiet`() {
        var fields = Samples.v2()
        fields["quiet"] = nil
        let old = PanelModel.make(status: Samples.status(fields), smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(!old.quiet.enabled)
        let none = PanelModel.make(status: nil, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(!none.quiet.enabled && !none.quiet.on)
    }
}

/// A sleep that lasts until `open`: the controller's wake-up fires when the test says, not after real seconds.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            waiting.append(continuation)
            lock.unlock()
        }
    }
    /// The wake-ups waiting now.
    var count: Int { lock.withLock { waiting.count } }
    func open() {
        lock.lock()
        let all = waiting
        waiting = []
        lock.unlock()
        all.forEach { $0.resume() }
    }
}

/// (8 Dec) A quiet held until it is turned off survives a relaunch of the app, while fancurve still reports it.
@MainActor
struct HeldQuietRelaunchTests {
    @MainActor private final class Detector: CallDetecting {
        var onChange: (@MainActor (MicrophoneReading) -> Void)?
        func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) {
            self.onChange = onChange
            onChange(.free)
        }
        func refresh() {}
    }

    @MainActor private final class World {
        var now: TimeInterval = 100
        var effects: [CallQuiet.Effect] = []
        var saved: [Bool] = []
        let detector = Detector()
        let heldBefore: Bool
        init(heldBefore: Bool) { self.heldBefore = heldBefore }
        lazy var controller: CallController = {
            let controller = CallController(
                detector: detector, setting: .ask, clock: { [unowned self] in now }, sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
                heldBefore: heldBefore, persistHeld: { [unowned self] in saved.append($0) }, perform: { [unowned self] in effects.append($0) })
            controller.start()
            return controller
        }()
    }

    @Test func `holding the quiet is saved and ending it clears it`() {
        let world = World(heldBefore: false)
        world.controller.tick(available: true)
        world.controller.setQuiet(true)
        #expect(world.saved == [true] && world.controller.machine.phase == .held)
        world.controller.endNow()
        #expect(world.saved == [true, false] && world.controller.machine.phase == .idle)
        world.controller.setQuiet(true)
        world.controller.setQuiet(false)
        #expect(world.saved == [true, false, true, false])
    }

    @Test func `a relaunch finds the quiet still on and goes on renewing it`() {
        let world = World(heldBefore: true)
        world.controller.tick(available: false, reported: false)
        #expect(world.effects.isEmpty && world.controller.machine.phase == .idle)
        world.controller.tick(available: true, reported: true)
        #expect(world.effects == [.send("quiet 150")] && world.controller.machine.phase == .held)
        world.now = 161
        world.controller.tick(available: true, reported: true)
        #expect(world.effects == [.send("quiet 150"), .send("quiet 150")])
    }

    @Test func `a relaunch that finds the quiet gone forgets it`() {
        let world = World(heldBefore: true)
        world.controller.tick(available: true, reported: false)
        #expect(world.effects.isEmpty && world.saved == [false] && world.controller.machine.phase == .idle)
        world.now = 400
        world.controller.tick(available: true, reported: true)
        #expect(world.effects.isEmpty && world.controller.machine.phase == .idle)
    }
}

@MainActor
struct QuietFansControllerTests {
    @MainActor private final class Detector: CallDetecting {
        var onChange: (@MainActor (MicrophoneReading) -> Void)?
        func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) {
            self.onChange = onChange
            onChange(.free)
        }
        func refresh() {}
    }

    @MainActor private final class World {
        var now: TimeInterval = 0
        var effects: [CallQuiet.Effect] = []
        let detector = Detector()
        fileprivate let gate = Gate()
        lazy var controller: CallController = {
            let gate = gate
            let controller = CallController(
                detector: detector, setting: .ask, clock: { [unowned self] in now }, sleep: { _ in await gate.wait() },
                perform: { [unowned self] in effects.append($0) })
            controller.start()
            controller.tick(available: true)
            return controller
        }()
    }

    @Test func `the switch turns the quiet on and off with and without a call`() {
        let world = World()
        world.controller.setQuiet(true)
        #expect(world.effects == [lease] && world.controller.machine.phase == .held)
        world.controller.setQuiet(false)
        #expect(world.effects == [lease, off] && world.controller.machine.phase == .idle)
        world.detector.onChange?(.use(chrome))
        world.controller.answer(quiet: false)
        world.effects = []
        world.controller.setQuiet(true)
        #expect(world.effects == [lease] && world.controller.machine.phase == .quiet)
        world.controller.setQuiet(false)
        #expect(world.effects == [lease, off] && world.controller.machine.phase == .declined)
    }

    @Test func `when a tick comes at the deadline the question is asked and the card counts down`() {
        let world = World()
        world.controller.setting = .always
        world.detector.onChange?(.use(chrome))
        world.now = 30
        world.detector.onChange?(.free)
        #expect(world.controller.alarmAt == 45)
        world.now = 45
        world.controller.tick(available: true)
        #expect(world.effects.suffix(2) == [.confirm, .send("quiet 30")])
        #expect(world.controller.alarmAt == 55)
        world.now = 48.2
        #expect(world.controller.card == CallCard(app: "Google Chrome", endsIn: 7))
        world.controller.answerEnd(stay: true)
        #expect(world.effects.suffix(2) == [.withdraw, lease])
        #expect(world.controller.card == nil && world.controller.alarmAt == nil)
    }

    @Test func `the timer asks the end of a call when no tick comes`() async {
        let world = World()
        world.controller.setting = .always
        world.detector.onChange?(.use(chrome))
        world.now = 30
        world.detector.onChange?(.free)
        #expect(world.controller.alarmAt == 45)
        // No tick: only the clock moves to the deadline and the wake-up fires.
        world.now = 45
        for _ in 0..<100 where world.gate.count == 0 { await Task.yield() }
        world.gate.open()
        for _ in 0..<100 where world.effects.last != shortLease { await Task.yield() }
        #expect(world.effects.suffix(2) == [.confirm, shortLease] && world.controller.machine.phase == .confirming)
        // And the answer that never comes: the next wake-up ends the question.
        #expect(world.controller.alarmAt == 55)
        world.now = 55
        for _ in 0..<100 where world.gate.count == 0 { await Task.yield() }
        world.gate.open()
        for _ in 0..<100 where world.effects.last != off { await Task.yield() }
        #expect(world.effects.suffix(2) == [.withdraw, off] && world.controller.machine.phase == .idle)
    }
}
