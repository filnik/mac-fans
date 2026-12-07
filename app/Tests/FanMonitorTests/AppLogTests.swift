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
}
