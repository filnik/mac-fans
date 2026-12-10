import CoreAudio
import Foundation
import Sparkle
import Testing
@testable import FanMonitor

/// The app's lines in the unified log: what is said once, what is counted, and the reasons the log gives.
struct AppLogTests {
    @Test func `a failure run says the first of each kind and then a count every period and the totals at the end`() {
        var run = FailureRun<String>(every: 600)
        let none = run.succeeded(now: 0)
        let says = [
            run.failed("a", now: 0), run.failed("a", now: 5), run.failed("b", now: 10), run.failed("a", now: 300),
            run.failed("a", now: 600), run.failed("a", now: 900),
        ]
        let summary = run.succeeded(now: 1000), open = run.isOpen, again = run.succeeded(now: 1001), next = run.failed("a", now: 2000)
        #expect(none == nil)
        #expect(says == [.first, .quiet, .first, .quiet, .reminder(count: 3, seconds: 600), .quiet])
        #expect(summary == .init(total: 6, kinds: ["a": 5, "b": 1], seconds: 1000))
        #expect(!open && again == nil && next == .first)
    }

    @Test func `a failure run tells sixteen kinds apart and only counts the others`() {
        var run = FailureRun<Int>(every: 600)
        let firsts = (0..<16).map { run.failed($0, now: 0) }
        let others = [run.failed(16, now: 1), run.failed(17, now: 2)]
        let kinds = run.kinds.count, total = run.succeeded(now: 3)?.total
        #expect(firsts.allSatisfy { $0 == .first } && others == [.quiet, .quiet] && kinds == 16 && total == 18)
    }

    @Test func `changes are logged once and the first value counts as one`() {
        var seen = LogChanges<Bool>()
        let changes = [false, false, false, true, true, false].map { seen.changed($0) }
        #expect(changes == [true, false, false, true, false, true])
    }

    @Test func `an unknown microphone spell is logged when it starts and when it ends with its length`() {
        var spells = UnknownSpells(), fresh = UnknownSpells()
        let changes = [
            spells.update(.free, now: 0), spells.update(.unknown, now: 10), spells.update(.unknown, now: 20),
            spells.update(.use(MicrophoneUse(app: nil)), now: 70.5), spells.update(.free, now: 80),
        ]
        let first = fresh.update(.unknown, now: 0)
        #expect(changes == [nil, .entered(from: "free"), nil, .left(to: "in use", seconds: 60.5), nil])
        #expect(first == .entered(from: "none yet"))
    }

    @Test func `the automatic service update says why it waits`() throws {
        let app = AppVersion(version: "1.1", build: 4)
        var service = try #require(Samples.status(Samples.v2())?.v2)
        service.service = .init(version: "1.0", build: 9)
        func wait(idle: Bool = true, app: AppVersion? = app, sent: Double? = nil) -> ServiceUpdateWait? {
            service.serviceUpdateWait(callIdle: idle, app: app,
                                      manualSent: sent.map { Samples.now.addingTimeInterval(-$0) }, now: Samples.now)
        }
        #expect(wait() == nil)
        #expect(wait(idle: false) == .call && wait(app: nil) == .noAppVersion)
        #expect(wait(sent: 2) == .manualJustSent && wait(sent: 10) == nil)
        service.quiet?.active = true
        #expect(wait() == .quiet)
        service.quiet?.active = false
        service.manual.active = true
        #expect(wait() == .manual)
        service.manual.active = false
        service.service = .init(version: "1.1", build: 4)
        #expect(wait() == .notOlder && !service.canUpdateService(callIdle: true, app: app))
    }

    @Test func `a command goes to the log as its first word and anything else as other`() {
        #expect(ClientLog.verb("energy-mode ac 2") == "energy-mode")
        #expect(ClientLog.verb("procs") == "procs")
        #expect(ClientLog.verb("/Users/someone/x run") == "other")
        #expect(ClientLog.verb("Quiet 30") == "other")
    }

    @Test func `a Core Audio selector goes to the log as its four characters`() {
        #expect(AudioReadLog.code(kAudioDevicePropertyDeviceIsRunningSomewhere) == "'gone'")
        #expect(AudioReadLog.code(1) == "1")
    }

    @Test func `error domains go to the log as fixed names and the rest as other`() {
        #expect(LogCode(NSError(domain: NSOSStatusErrorDomain, code: -50)).description == "OSStatus -50")
        #expect(LogCode(NSError(domain: "SMAppServiceErrorDomain", code: 1)).description == "SMAppService 1")
        #expect(LogCode(NSError(domain: "Alice's own domain", code: 7)).description == "other 7")
    }

    @MainActor @Test func `Sparkle finds every callback the update log listens to, and the question at the first launch`() {
        let log = UpdateLog(notice: UpdateNotice(defaults: UserDefaults(suiteName: "AppLogTests-\(UUID().uuidString)")!))
        let selectors = [
            #selector(SPUUpdaterDelegate.updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)),
            #selector(SPUUpdaterDelegate.updaterWillRelaunchApplication(_:)),
            #selector(SPUUpdaterDelegate.updater(_:mayPerform:)), #selector(SPUUpdaterDelegate.updater(_:didFindValidUpdate:)),
            #selector(SPUUpdaterDelegate.updaterDidNotFindUpdate(_:error:)), #selector(SPUUpdaterDelegate.updater(_:didDownloadUpdate:)),
            #selector(SPUUpdaterDelegate.updater(_:failedToDownloadUpdate:error:)), #selector(SPUUpdaterDelegate.updater(_:willInstallUpdate:)),
            #selector(SPUUpdaterDelegate.updater(_:didAbortWithError:)), #selector(SPUUpdaterDelegate.updater(_:didFinishUpdateCycleFor:error:)),
            #selector(SPUUpdaterDelegate.updaterShouldPromptForPermissionToCheck(forUpdates:)),
        ]
        for selector in selectors { #expect(log.responds(to: selector)) }
    }

    @Test func `a refused command goes to the log with fancurve's code and anything odd as other`() {
        #expect(ClientLog.code("max-cooling") == "max-cooling" && ClientLog.code("permission denied") == "permission denied")
        #expect(ClientLog.code("/Users/someone/secret") == "other" && ClientLog.code(String(repeating: "a", count: 41)) == "other")
    }

    // (review 11) labelled as Remove, Update and Repair judge the fans (review 13: `FanHandback.proven`, where an unread
    // Ftst is no proof), so the line never contradicts the "remove: done" after it; it holds the fan modes and Ftst,
    // nothing else
    @Test func `the handback line names who has the fans, the fan modes and what Ftst means`() {
        #expect(ServiceLog.handback(text: .init(modes: [0, 0], ftst: -1)) == "back with macOS (modes 0 0, no Ftst on this Mac)")
        #expect(ServiceLog.handback(text: .init(modes: [0, 0], ftst: -2)) == "NOT confirmed (modes 0 0, Ftst not readable)")
        #expect(ServiceLog.handback(text: .init(modes: [], ftst: -2)) == "back with macOS (no fans, Ftst not readable)")
        #expect(ServiceLog.handback(text: .init(modes: [1, 0], ftst: 1)) == "NOT back: a fan in manual (modes 1 0, Ftst 1)")
        #expect(ServiceLog.handback(text: .init(modes: [1, 1], ftst: 0)) == "NOT back: every fan in manual (modes 1 1, Ftst 0)")
        #expect(ServiceLog.handback(text: .init(modes: [3, 3], ftst: 1)) == "NOT back: macOS holds them while Ftst is set (modes 3 3, Ftst 1)")
        #expect(ServiceLog.handback(text: .init(modes: [0, 3], ftst: 1)) == "NOT back: a fan let go while Ftst is set (modes 0 3, Ftst 1)")
        #expect(ServiceLog.handback(text: .init(modes: [0, -1], ftst: 0)) == "NOT confirmed (modes 0 -1, Ftst 0)")
        #expect(ServiceLog.handback(text: .init(modes: [], ftst: 0, readable: false)) == "NOT confirmed (the SMC could not be read)")
    }

    @Test func `a check that finds no update is not logged again as an aborted update`() {
        #expect(UpdateLog.isNoUpdate(NSError(domain: SUSparkleErrorDomain, code: 1001)))
        #expect(!UpdateLog.isNoUpdate(NSError(domain: SUSparkleErrorDomain, code: 4005)))
        #expect(!UpdateLog.isNoUpdate(NSError(domain: NSCocoaErrorDomain, code: 1001)))
    }
}

/// The calls category: every question, answer and quiet with its reason (7 Dec: the app logged nothing about calls).
struct CallLogTests {
    private func lines(_ effects: [CallQuiet.Effect], _ before: CallQuiet.Phase, _ after: CallQuiet.Phase, _ cause: CallLog.Cause,
                       setting: CallSetting = .ask, use: MicrophoneUse? = nil) -> [String] {
        CallLog.lines(effects, from: before, to: after, cause: cause, setting: setting, use: use).map(\.text)
    }

    @Test func `a call asks and the answer starts the quiet or leaves the fans alone`() {
        #expect(lines([.ask(app: "Zoom")], .idle, .asking, .microphone)
            == ["call: Zoom is using the microphone: asking whether to quiet the fans"])
        #expect(lines([.withdraw, .send("quiet 150")], .asking, .quiet, .answer(quiet: true))
            == ["quiet asked for 150 s: Quiet Fans answered"])
        #expect(lines([.withdraw], .asking, .declined, .answer(quiet: false))
            == ["answer: Not Now, the fans stay as they are for this call"])
        #expect(lines([], .declined, .idle, .clock) == ["call over: the microphone has been free for 15 s"])
    }

    @Test func `quiet is asked and renewed and ended each with its reason`() {
        #expect(lines([.send("quiet 150")], .idle, .quiet, .microphone, setting: .always)
            == ["quiet asked for 150 s: During calls is Always"])
        let renewed = CallLog.lines([.send("quiet 150")], from: .quiet, to: .quiet, cause: .clock, setting: .always)
        #expect(renewed == [CallLog.Line(text: "quiet renewed for 150 s", routine: true)])
        #expect(lines([.send("quiet off")], .quiet, .idle, .clock) == ["quiet ended: the microphone has been free for 15 s"])
        #expect(lines([.send("quiet off")], .quiet, .idle, .setting, setting: .off) == ["quiet ended: During calls set to Off"])
        #expect(lines([.send("quiet off")], .quiet, .declined, .endNow) == ["quiet ended: End Now"])
        #expect(lines([.withdraw], .asking, .idle, .clock) == ["question withdrawn: the microphone has been free for 15 s"])
    }

    @Test func `the end of a call is asked and answered and runs out each with its reason`() {
        #expect(lines([.confirm], .quiet, .confirming, .clock)
            == ["call seems over: the microphone has been free for 15 s: asking whether to stay quiet, back to normal in 10 s without an answer"])
        #expect(lines([.confirm, .send("quiet 30")], .quiet, .confirming, .clock).last
            == "quiet lease shortened to 30 s while the question is open")
        #expect(lines([.withdraw, .send("quiet 150")], .confirming, .held, .stay(true))
            == ["quiet asked for 150 s: Stay Quiet answered, until turned off"])
        #expect(lines([.withdraw, .send("quiet off")], .confirming, .idle, .stay(false)) == ["quiet ended: Back to Normal answered"])
        #expect(lines([.withdraw, .send("quiet off")], .confirming, .idle, .clock)
            == ["question withdrawn: no answer in 10 s", "quiet ended: no answer in 10 s"])
        #expect(lines([.withdraw], .confirming, .quiet, .microphone)
            == ["question withdrawn: the microphone is in use again, the same call goes on"])
        #expect(lines([.send("quiet 150")], .held, .held, .clock) == ["quiet renewed for 150 s"])
    }

    @Test func `the log gives the real cause of a quiet that ends or a question that ends`() {
        func why(_ reason: CallQuiet.Reason, _ effects: [CallQuiet.Effect], _ before: CallQuiet.Phase, _ after: CallQuiet.Phase) -> [String] {
            CallLog.lines(effects, from: before, to: after, cause: .clock, setting: .always, reason: reason).map(\.text)
        }
        #expect(why(.leaseOver, [.send("quiet off")], .quiet, .idle)
            == ["quiet ended: the microphone has been free for 15 s and the lease ran out"])
        #expect(why(.serviceGone, [.send("quiet off")], .quiet, .idle)
            == ["quiet ended: the microphone has been free for 15 s and the fan service is gone"])
        #expect(why(.notReported, [.send("quiet off")], .quiet, .idle)
            == ["quiet ended: the microphone has been free for 15 s and the fan service no longer reports quiet"])
        #expect(why(.newCall, [.withdraw, .send("quiet 150")], .confirming, .quiet)
            == ["question withdrawn: a new call started as the question ran out, During calls is Always", "quiet renewed for 150 s"])
        #expect(why(.sameCall, [.withdraw], .confirming, .quiet)
            == ["question withdrawn: the microphone is in use again, the same call goes on"])
    }

    @Test func `a command the full queue drops is logged once and then counted`() {
        let first = ClientLog.droppedLine(.first, verb: "quiet", limit: 64)
        #expect(first == "command queue full (64 waiting, fancurve slow or gone): dropped the oldest, a quiet")
        #expect(ClientLog.droppedLine(.quiet, verb: "quiet", limit: 64) == nil)
        #expect(ClientLog.droppedLine(.reminder(count: 30, seconds: 600), verb: "manual", limit: 64)
            == "command queue still full: 30 more dropped in 10 min, the last a manual")
    }

    @Test func `the Quiet Fans switch says whether the quiet ends with the call`() {
        #expect(lines([.send("quiet 150")], .idle, .held, .control(on: true)) == ["quiet asked for 150 s: Quiet Fans turned on, until turned off"])
        #expect(lines([.send("quiet 150")], .declined, .quiet, .control(on: true))
            == ["quiet asked for 150 s: Quiet Fans turned on, until the call ends"])
        #expect(lines([.send("quiet off")], .held, .idle, .control(on: false)) == ["quiet ended: Quiet Fans turned off"])
        // A call the app took for over at the moment the microphone came back: the end comes first, then the new question.
        #expect(lines([.ask(app: "Zoom")], .declined, .asking, .microphone)
            == ["call over: the microphone has been free for 15 s", "call: Zoom is using the microphone: asking whether to quiet the fans"])
        #expect(lines([.send("quiet 150")], .idle, .held, .resume)
            == ["quiet asked for 150 s: the app started again, the quiet held until turned off is still on"])
    }

    @Test func `a call that asks nothing says why`() {
        let zoom = MicrophoneUse(app: "Zoom")
        #expect(lines([], .idle, .idle, .microphone, setting: .off, use: zoom)
            == ["call: Zoom is using the microphone: nothing to do, During calls is Off"])
        #expect(lines([], .idle, .idle, .microphone, use: MicrophoneUse(app: nil))
            == ["call: an app is using the microphone: nothing to do, the fan service is not running or cannot quiet the fans"])
        #expect(lines([], .idle, .idle, .clock, use: zoom).isEmpty && lines([], .quiet, .quiet, .microphone, use: zoom).isEmpty)
    }

    @Test func `a failed command is named by its first word and why and a timeout is left to its own line`() {
        #expect(ClientLog.failure("quiet 150", DaemonClient.Failure.refused("max-cooling")) == .init(verb: "quiet", why: "refused (max-cooling)"))
        #expect(ClientLog.failure("auto", DaemonClient.Failure.badReply)?.why == "a reply that could not be read")
        #expect(ClientLog.failure("auto", DaemonClient.Failure.unavailable)?.why == "nobody listening on the socket")
        #expect(ClientLog.failure("auto", NSError(domain: NSPOSIXErrorDomain, code: 32))?.why == "error POSIX 32")
        #expect(ClientLog.failure("auto", DaemonClient.Failure.lateReply) == nil && ClientLog.failure("auto", DaemonClient.Failure.notDelivered) == nil)
    }

    @Test func `the same failed command is logged once and then counted`() {
        // A code no other test uses: the run is shared by the whole process.
        let error = DaemonClient.Failure.refused("test-\(UUID().uuidString.prefix(8).lowercased())")
        let says = [0.0, 60, 120].map { ClientLog.failed("quiet 150", error, now: $0) }
        #expect(says == [.first, .quiet, .quiet])
        #expect(ClientLog.failed("quiet 150", DaemonClient.Failure.lateReply) == nil)
    }
}
