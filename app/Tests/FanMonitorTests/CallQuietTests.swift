import CoreAudio
import AppKit
import Foundation
import Testing
@testable import FanMonitor

struct CallQuietTests {
    private let chrome = MicrophoneUse(app: "Google Chrome")
    private let lease = CallQuiet.Effect.send("quiet 150")
    private let off = CallQuiet.Effect.send("quiet off")

    /// A machine that asked at second 0 and got `quiet` as the answer.
    private func quiet() -> CallQuiet {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        _ = machine.answer(quiet: true, now: 0)
        return machine
    }

    @Test func `a call asks once and waits`() {
        var machine = CallQuiet()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 0).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 1) == [.ask(app: "Google Chrome")])
        #expect(machine.phase == .asking)
        #expect(machine.app == "Google Chrome")
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 6).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 600).isEmpty)
    }

    @Test func `Quiet Fans takes the lease and withdraws the question`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(machine.answer(quiet: true, now: 3) == [.withdraw, lease])
        #expect(machine.phase == .quiet)
        #expect(machine.answer(quiet: true, now: 4).isEmpty)
    }

    @Test func `Not Now is not asked again for the same call`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(machine.answer(quiet: false, now: 2) == [.withdraw])
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 300).isEmpty)
        // The microphone drops for less than the grace: still the same call.
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 301).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 310).isEmpty)
        #expect(machine.phase == .declined)
    }

    @Test func `the next call asks again`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        _ = machine.answer(quiet: false, now: 2)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 100).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 115).isEmpty)
        #expect(machine.phase == .idle)
        #expect(machine.step(use: MicrophoneUse(app: "Zoom"), setting: .ask, available: true, now: 200) == [.ask(app: "Zoom")])
    }

    @Test func `the end of the call is asked after the grace and not before`() {
        var machine = quiet()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 30).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 44.9).isEmpty)
        #expect(machine.phase == .quiet)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 45) == [.confirm, .send("quiet 30")])
        #expect(machine.phase == .confirming && machine.isQuiet)
        #expect(machine.confirmUntil == 55)
    }

    @Test func `a short drop keeps the quiet and starts the grace again`() {
        var machine = quiet()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 30).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 40).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 50).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 64).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 65) == [.confirm, .send("quiet 30")])
    }

    @Test func `an unanswered question goes away with the call`() {
        var machine = CallQuiet()
        _ = machine.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 10).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 25) == [.withdraw])
        #expect(machine.phase == .idle)
    }

    @Test func `the lease is renewed every minute while the call is on`() {
        var machine = quiet()
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 59).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 60) == [lease])
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 65).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 121) == [lease])
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 180).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 181) == [lease])
    }

    @Test func `no renewal while the microphone is free`() {
        var machine = quiet()
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 55).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 62).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 63) == [lease])
    }

    @Test func `a renewal goes out even when fancurve stopped answering`() {
        // fancurve restarted and forgot the quiet: the same command starts it again.
        var machine = quiet()
        #expect(machine.step(use: chrome, setting: .ask, available: false, now: 60) == [lease])
    }

    @Test func `Always starts without asking`() {
        var machine = CallQuiet()
        #expect(machine.step(use: chrome, setting: .always, available: true, now: 0) == [lease])
        #expect(machine.phase == .quiet)
        #expect(machine.step(use: nil, setting: .always, available: true, now: 10).isEmpty)
        #expect(machine.step(use: nil, setting: .always, available: true, now: 25) == [.confirm, .send("quiet 30")])
        #expect(machine.step(use: nil, setting: .always, available: true, now: 35) == [.withdraw, off])
    }

    @Test func `Off does nothing`() {
        var machine = CallQuiet()
        #expect(machine.step(use: chrome, setting: .off, available: true, now: 0).isEmpty)
        #expect(machine.phase == .idle)
    }

    @Test func `nothing without a fancurve that knows quiet`() {
        var machine = CallQuiet()
        #expect(machine.step(use: chrome, setting: .ask, available: false, now: 0).isEmpty)
        #expect(machine.step(use: chrome, setting: .always, available: false, now: 5).isEmpty)
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 10) == [.ask(app: "Google Chrome")])
    }

    @Test func `switching the setting during a call`() {
        var asking = CallQuiet()
        _ = asking.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(asking.step(use: chrome, setting: .always, available: true, now: 1) == [.withdraw, lease])

        var dropped = CallQuiet()
        _ = dropped.step(use: chrome, setting: .ask, available: true, now: 0)
        #expect(dropped.step(use: chrome, setting: .off, available: true, now: 1) == [.withdraw])
        #expect(dropped.phase == .idle)

        var machine = quiet()
        #expect(machine.step(use: chrome, setting: .off, available: true, now: 20) == [off])
        #expect(machine.step(use: chrome, setting: .off, available: true, now: 25).isEmpty)
    }

    @Test func `End Now lets go and stays out for the rest of the call`() {
        var machine = quiet()
        #expect(machine.endNow() == [off])
        #expect(machine.step(use: chrome, setting: .ask, available: true, now: 120).isEmpty)
        #expect(machine.step(use: chrome, setting: .always, available: true, now: 125).isEmpty)
        #expect(machine.phase == .declined)
    }

    @Test func `End Now reaches fancurve even when this app did not start the quiet`() {
        var machine = CallQuiet()
        #expect(machine.endNow() == [off])
        #expect(machine.phase == .idle)
    }

    @Test func `the lease outlives a missed renewal and the app that died`() {
        // The app never says goodbye: fancurve lets go by itself when the lease runs out.
        #expect(Double(CallQuiet.lease) >= 2 * CallQuiet.renewEvery + CallQuiet.grace + CallQuiet.confirmFor)
        #expect((30...600).contains(CallQuiet.lease))
        // Started again during the same call, the app knows nothing and asks.
        var relaunched = CallQuiet()
        #expect(relaunched.step(use: chrome, setting: .ask, available: true, now: 5000) == [.ask(app: "Google Chrome")])
    }

    // (6 Dec, S02) A read Core Audio fails used to count as a free microphone.
    @Test func `a microphone that cannot be read never ends a call and starts none`() {
        var idle = CallQuiet()
        #expect(idle.step(use: nil, unknown: true, setting: .always, available: true, now: 0).isEmpty && idle.phase == .idle)
        var machine = quiet()
        // Unknown for longer than the grace: the quiet stays and its lease is renewed.
        #expect(machine.step(use: nil, unknown: true, setting: .ask, available: true, now: 30).isEmpty)
        #expect(machine.step(use: nil, unknown: true, setting: .ask, available: true, now: 60) == [lease])
        #expect(machine.phase == .quiet)
        // The grace counts only while the microphone reads free.
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 70).isEmpty)
        #expect(machine.step(use: nil, unknown: true, setting: .ask, available: true, now: 80).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 90).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 104.9).isEmpty)
        #expect(machine.step(use: nil, setting: .ask, available: true, now: 105) == [.confirm, .send("quiet 30")])
    }

    @Test func `the quiet command stays inside the bounds of fancurve`() {
        #expect(DaemonClient.quiet(seconds: 150) == "quiet 150")
        #expect(DaemonClient.quiet(seconds: 5) == "quiet 30")
        #expect(DaemonClient.quiet(seconds: 9000) == "quiet 600")
    }
}

@MainActor
struct CallControllerTests {
    @MainActor private final class FakeDetector: CallDetecting {
        var onChange: (@MainActor (MicrophoneReading) -> Void)?
        var refreshes = 0
        func start(onChange: @escaping @MainActor (MicrophoneReading) -> Void) {
            self.onChange = onChange
            onChange(.free)
        }
        func refresh() { refreshes += 1 }
    }

    @MainActor private final class World {
        var now: TimeInterval = 0
        var effects: [CallQuiet.Effect] = []
        var changes = 0
        let detector = FakeDetector()
        lazy var controller: CallController = {
            let controller = CallController(
                detector: detector, setting: .ask, clock: { [unowned self] in now }, sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
                perform: { [unowned self] in effects.append($0) })
            controller.onChange = { [unowned self] in changes += 1 }
            controller.start()
            controller.tick(available: true)
            return controller
        }()
    }

    @Test func `a call from the detector shows the card and the answer starts the quiet`() {
        let world = World()
        _ = world.controller
        world.detector.onChange?(.use(MicrophoneUse(app: "Zoom")))
        #expect(world.effects == [.ask(app: "Zoom")])
        #expect(world.controller.card == CallCard(app: "Zoom"))
        #expect(world.changes == 1)
        world.controller.answer(quiet: true)
        #expect(world.effects.suffix(2) == [.withdraw, .send("quiet 150")])
        #expect(world.controller.card == nil)
        #expect(world.changes == 2)
    }

    @Test func `ticks renew the lease and ask about the end of the call after the grace`() {
        let world = World()
        world.controller.setting = .always
        world.detector.onChange?(.use(MicrophoneUse(app: "Zoom")))
        world.effects = []
        for second in stride(from: 5, through: 125, by: 5) {
            world.now = TimeInterval(second)
            world.controller.tick(available: true)
        }
        #expect(world.effects == [.send("quiet 150"), .send("quiet 150")])
        world.detector.onChange?(.free)
        world.now = 139
        world.controller.tick(available: true)
        #expect(world.effects.count == 2)
        world.now = 140
        world.controller.tick(available: true)
        #expect(world.effects.suffix(2) == [.confirm, .send("quiet 30")])
        world.now = 150
        world.controller.tick(available: true)
        #expect(world.effects.suffix(2) == [.withdraw, .send("quiet off")])
    }

    @Test func `after End Now the ticks of the same call renew nothing`() {
        // Removing the service ends the quiet this way: a renewal would take it again while the energy mode is restored.
        let world = World()
        world.controller.setting = .always
        world.detector.onChange?(.use(MicrophoneUse(app: "Zoom")))
        world.controller.endNow()
        #expect(world.effects == [.send("quiet 150"), .send("quiet off")])
        for second in stride(from: 5, through: 300, by: 5) {
            world.now = TimeInterval(second)
            world.controller.tick(available: true)
        }
        #expect(world.effects.count == 2)
    }

    @Test func `Not Now takes the card away and nothing is sent`() {
        let world = World()
        _ = world.controller
        world.detector.onChange?(.use(MicrophoneUse(app: nil)))
        #expect(world.controller.card?.title == "An app is using the microphone")
        world.controller.answer(quiet: false)
        #expect(world.controller.card == nil)
        #expect(world.effects == [.ask(app: nil), .withdraw])
    }

    @Test func `the detector is read again every five seconds and not more often`() {
        let world = World()
        _ = world.controller
        #expect(world.detector.refreshes == 1)
        for second in 1...10 {
            world.now = TimeInterval(second)
            world.controller.tick(available: true)
        }
        #expect(world.detector.refreshes == 3)
        #expect(world.changes == 0)
    }

    // (6 Dec, S02) Unknown is "in a call" for the automatic service update, and before the first reading too.
    @Test func `a microphone that cannot be read holds the automatic service update back`() throws {
        let detector = FakeDetector()
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: detector, client: DaemonClient(path: "/dev/null"),
                                 loadStatus: { _, _ in nil }, handback: { .init(modes: [0, 0], ftst: 0) })
        var service = try #require(Samples.status(Samples.v2())?.v2)
        service.service = .init(version: "1.0", build: 9)
        func updates() -> Bool {
            service.canUpdateService(callIdle: store.callIdle, app: AppVersion(version: "1.1", build: 4))
        }
        #expect(!store.callIdle && store.inCall && !store.hasMicrophoneReading && !updates())
        store.start()
        #expect(store.callIdle && !store.inCall && store.hasMicrophoneReading && updates())
        detector.onChange?(.unknown)
        #expect(!store.callIdle && store.inCall && !store.hasMicrophoneReading && !updates())
        detector.onChange?(.free)
        #expect(store.callIdle && updates())
    }

    @Test func `a quiet call goes on while the microphone cannot be read`() {
        let world = World()
        world.controller.setting = .always
        world.detector.onChange?(.use(MicrophoneUse(app: "Zoom")))
        world.detector.onChange?(.unknown)
        world.effects = []
        for second in stride(from: 5, through: 125, by: 5) {
            world.now = TimeInterval(second)
            world.controller.tick(available: true)
        }
        #expect(world.effects == [.send("quiet 150"), .send("quiet 150")])
        #expect(world.controller.machine.phase == .quiet)
    }

    @Test func `starting twice keeps one detector callback`() {
        let world = World()
        world.controller.start()
        world.detector.onChange?(.use(MicrophoneUse(app: "Slack")))
        #expect(world.effects == [.ask(app: "Slack")])
    }
}

/// (6 Dec, S02) What the watcher reports when Core Audio does not answer: `flag` and `bundle` stand in for its reads.
@MainActor
struct MicrophoneWatcherTests {
    private final class Readings: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [MicrophoneReading] = []
        func add(_ reading: MicrophoneReading) { lock.withLock { all.append(reading) } }
        var last: MicrophoneReading? { lock.withLock { all.last } }
    }

    /// The first reading of a watcher with one client process, 7.
    private func reading(
        bundle: String? = "us.zoom.xos", flag: Bool?, listened: Bool = true
    ) async throws -> MicrophoneReading {
        let readings = Readings()
        let watcher = MicrophoneWatcher(listeners: .init(
            install: { id, _, _, _ in id == 7 && !listened ? nil : {} }, processes: { _ in [7] }, bundle: { _ in bundle }, flag: { _, _ in flag }))
        watcher.start { readings.add($0) }
        let deadline = ContinuousClock.now + .seconds(20)
        while readings.last == nil {
            try #require(ContinuousClock.now < deadline, "no reading from the watcher")
            try await Task.sleep(for: .milliseconds(1))
        }
        return try #require(readings.last)
    }

    @Test func `a call app that records is a call and one that does not leaves the microphone free`() async throws {
        #expect(try await reading(flag: true) == .use(MicrophoneUse(app: "Zoom")))
        #expect(try await reading(flag: false) == .free)
        #expect(try await reading(bundle: "com.apple.VoiceMemos", flag: nil) == .free)
    }

    @Test func `a read Core Audio fails is unknown and never a free microphone`() async throws {
        // Whether the call app records, who a client is, and the listener on a call app.
        #expect(try await reading(flag: nil) == .unknown)
        #expect(try await reading(bundle: nil, flag: false) == .unknown)
        #expect(try await reading(flag: false, listened: false) == .unknown)
    }

    @Test func `a list of clients that stops coming is unknown until it comes back`() async throws {
        let readings = Readings(), fails = Readings()
        let watcher = MicrophoneWatcher(listeners: .init(
            install: { _, _, _, _ in {} }, processes: { _ in fails.last == nil ? [7] : nil }, bundle: { _ in "us.zoom.xos" }, flag: { _, _ in false }))
        watcher.start { readings.add($0) }
        _ = await watcher.counts()
        fails.add(.unknown)
        watcher.refresh()
        let deadline = ContinuousClock.now + .seconds(20)
        while readings.last != .unknown {
            try #require(ContinuousClock.now < deadline, "the failed list was not reported: \(String(describing: readings.last))")
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// (7 Dec) Core Audio said "AudioObjectRemovePropertyListenerBlock: no object with given ID 152": the watcher removed the
/// listener of a process that had already left.
struct MicrophoneListenerTests {
    private final class Ledger: @unchecked Sendable {
        private let lock = NSLock()
        private var listed: [AudioObjectID] = [7, 8]
        private var installed: [AudioObjectID] = [], removed: [AudioObjectID] = []
        var processes: [AudioObjectID] { lock.withLock { listed } }
        func list(_ ids: [AudioObjectID]) { lock.withLock { listed = ids } }
        func install(_ id: AudioObjectID) -> MicrophoneListeners.Cancellation {
            lock.withLock { installed.append(id) }
            return { [self] in lock.withLock { removed.append(id) } }
        }
        var state: (installed: [AudioObjectID], removed: [AudioObjectID]) { lock.withLock { (installed, removed) } }
    }

    @MainActor @Test func `a process that left is not asked to remove its listener and one still there is at the end`() async throws {
        let ledger = Ledger()
        var watcher: MicrophoneWatcher? = MicrophoneWatcher(listeners: .init(
            install: { id, _, _, _ in id == AudioObjectID(kAudioObjectSystemObject) ? {} : ledger.install(id) },
            processes: { _ in ledger.processes }, bundle: { _ in "us.zoom.xos" }, flag: { _, _ in false }))
        watcher?.start { _ in }
        #expect(await watcher?.counts().watched == 2)
        ledger.list([8])
        watcher?.refresh()
        let deadline = ContinuousClock.now + .seconds(20)
        while await watcher?.counts().watched != 1 {
            try #require(ContinuousClock.now < deadline, "the process that left is still watched")
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(ledger.state.installed.sorted() == [7, 8] && ledger.state.removed.isEmpty)
        watcher = nil
        while ledger.state.removed.isEmpty {
            try #require(ContinuousClock.now < deadline, "the listener of the process still there was left behind")
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(ledger.state.removed == [8])
    }
}

struct CallAppsTests {
    @Test func `browsers and call apps are known by bundle and by helper`() {
        #expect(CallApps.name(forBundle: "com.google.Chrome") == "Google Chrome")
        #expect(CallApps.name(forBundle: "com.google.Chrome.helper") == "Google Chrome")
        #expect(CallApps.name(forBundle: "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan") == "Google Chrome")
        #expect(CallApps.name(forBundle: "com.apple.WebKit.GPU") == "Safari")
        #expect(CallApps.name(forBundle: "us.zoom.xos") == "Zoom")
        #expect(CallApps.name(forBundle: "com.tinyspeck.slackmacgap.helper") == "Slack")
        #expect(CallApps.name(forBundle: "com.microsoft.teams2") == "Microsoft Teams")
        #expect(CallApps.name(forBundle: "com.apple.avconferenced") == "FaceTime")
        // The log names the list's identifier, never a web app's own.
        #expect(CallApps.entry(forBundle: "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan")?.bundle == "com.google.Chrome")
    }

    @Test func `other apps that record are not calls`() {
        #expect(CallApps.name(forBundle: "com.apple.VoiceMemos") == nil)
        #expect(CallApps.name(forBundle: "com.google.Chromecast") == nil)
        #expect(CallApps.name(forBundle: "com.apple.QuickTimePlayerX") == nil)
        #expect(CallApps.name(forBundle: "") == nil)
    }
}

struct QuietStatusTests {
    private let quiet: [String: Any] = [
        "quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "curve_level": 3, "target_rpm": 0,
    ]

    private func model(_ changes: [String: Any], call: CallCard? = nil, calls: CallSetting = .ask) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2(changes)), smc: Samples.smc(manual: false, rpm: 1400), fallbackCurve: .standard,
            now: Samples.now, call: call, calls: calls)
    }

    @Test func `the status carries the quiet and its end`() {
        let status = Samples.status(Samples.v2(quiet))
        #expect(status?.reason == .quiet)
        #expect(status?.v2?.quiet == StatusV2.Quiet(active: true, until: 1_764_680_150))
        #expect(status?.v2?.isQuiet == true)
        #expect(status?.isSafetyMaximum == false)
        let idle = Samples.status(Samples.v2(["quiet": ["active": false, "until": NSNull()]]))
        #expect(idle?.v2?.quiet == StatusV2.Quiet(active: false, until: nil))
        #expect(idle?.v2?.isQuiet == false)
    }

    @Test func `a fancurve from before the quiet has no quiet field`() {
        var fields = Samples.v2()
        fields["quiet"] = nil
        let status = Samples.status(fields)
        #expect(status?.v2 != nil)
        #expect(status?.v2?.quiet == nil)
    }

    @Test func `manual is suspended during a quiet call`() {
        let status = Samples.status(Samples.v2(quiet.merging(["manual": ["active": true, "percent": 60, "until": NSNull()]]) { $1 }))
        #expect(status?.manual == nil)
        #expect(status?.manualSuspended == true)
    }

    @Test func `the quiet card ends the quiet and the slider waits`() {
        let model = model(quiet)
        #expect(model.card.title == "Quiet for your call")
        #expect(model.card.detail == "Fans with Apple until the call ends. Energy mode Automatic, or Low Power if the chip gets hot. Max cooling still applies.")
        #expect(model.card.button == "End Now")
        #expect(model.card.action == .endQuiet)
        #expect(model.card.icon == .call)
        #expect(!model.hand.enabled)
        #expect(model.profile.paused)
        #expect(model.ladder.level == 3)
        #expect(model.ladder.style == .would)
        #expect(model.menu.tone == .plain)
    }

    @Test func `a suspended manual says when it comes back`() {
        let model = model(quiet.merging(["manual": ["active": true, "percent": 60, "until": NSNull()]]) { $1 })
        #expect(model.card.title == "Quiet for your call")
        #expect(model.card.detail.hasSuffix(" Manual resumes after the call."))
    }

    @Test func `the menu bar shows the tortoise while quiet is on and never with the hand`() {
        let calm = model([:])
        #expect(!calm.menu.quiet && !calm.menu.accessibilityLabel.contains("Quiet Fans on"))
        let call = model(quiet)
        #expect(call.menu.quiet && !call.menu.hand && call.menu.accessibilityLabel.hasSuffix(". Quiet Fans on"))
        // Manual is suspended: the hand is not drawn, the tortoise is.
        let manual = model(quiet.merging(["manual": ["active": true, "percent": 60, "until": NSNull()]]) { $1 })
        #expect(manual.menu.quiet && !manual.menu.hand)
        // Stay Quiet, or Quiet Fans with no call.
        let held = PanelModel.make(
            status: Samples.status(Samples.v2([:])), smc: Samples.smc(manual: false, rpm: 1400), fallbackCurve: .standard,
            now: Samples.now, quiet: .held)
        #expect(held.menu.quiet && !held.menu.hand)
        #expect(MenuBarLabel.change(from: (calm.menu, false), to: call.menu, dark: false) == .redraw)
    }

    @MainActor @Test func `the menu bar draws the tortoise in the place of the hand`() {
        let calm = model([:]).menu, call = model(quiet).menu
        let title = MenuBarLabel.title(call, dark: false, plain: .black)
        #expect(NSImage(systemSymbolName: MenuBarLabel.quietSymbol, accessibilityDescription: nil) != nil)
        #expect(MenuBarLabel.image(calm, title: title) == nil && MenuBarLabel.image(call, title: title) != nil)
        var both = call
        both.hand = true
        #expect(MenuBarLabel.image(both, title: title)?.size == MenuBarLabel.image(call, title: title)?.size)
    }

    @Test func `max cooling wins over the quiet card`() {
        let model = model(quiet.merging(["reason": "emergency", "level": 6, "target_rpm": -1, "average": 106.0]) { $1 })
        #expect(model.card.title == "Max cooling: fans at full speed")
        #expect(model.card.button == nil)
        #expect(model.menu.tone == .red)
    }

    @Test func `a waiting call puts the badge and the question on the panel`() {
        let asked = model([:], call: CallCard(app: "Google Chrome"))
        #expect(asked.menu.badge)
        #expect(asked.menu.accessibilityLabel.hasSuffix(". Google Chrome is using the microphone"))
        #expect(asked.call?.title == "Google Chrome is using the microphone")
        let calm = model([:])
        #expect(!calm.menu.badge)
        #expect(calm.call == nil)
    }

    @Test func `settings show the choice for calls`() {
        #expect(model([:]).settings.calls == .ask)
        #expect(model([:], calls: .always).settings.calls == .always)
        #expect(CallSetting.allCases.map(\.label) == ["Ask", "Always", "Off"])
    }

    @Test func `the call notification maps its buttons to the answer`() {
        #expect(CallNotice.answer(action: CallNotice.accept) == true)
        #expect(CallNotice.answer(action: CallNotice.decline) == false)
        #expect(CallNotice.answer(action: "com.apple.UNNotificationDefaultActionIdentifier") == nil)
    }
}
