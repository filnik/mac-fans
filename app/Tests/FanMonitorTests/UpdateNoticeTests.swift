import Foundation
import Sparkle
import Testing
@testable import FanMonitor

struct UpdateNoticeTests {
    private func notice() -> UpdateNotice {
        UpdateNotice(defaults: UserDefaults(suiteName: "UpdateNoticeTests-\(UUID().uuidString)")!)
    }

    private let old = AppVersion(version: "0.1.3", build: 4), new = AppVersion(version: "0.1.4", build: 5)

    @Test func `only the first launch after a silent install announces it and only once`() {
        let notice = notice()
        #expect(notice.versionToAnnounce(old) == nil)
        notice.stagedSilently(build: 5)
        #expect(notice.versionToAnnounce(new) == "0.1.4")
        #expect(notice.versionToAnnounce(new) == nil)
        #expect(notice.defaults.object(forKey: UpdateNotice.stagedKey) == nil)
    }

    @Test func `a first install and a launch without a version change and an update the user installed say nothing`() {
        let first = notice()
        first.stagedSilently(build: 5)
        #expect(first.versionToAnnounce(new) == nil)

        let failed = notice()
        _ = failed.versionToAnnounce(old)
        failed.stagedSilently(build: 5)
        #expect(failed.versionToAnnounce(old) == nil)
        #expect(failed.versionToAnnounce(new) == "0.1.4")

        let byHand = notice()
        _ = byHand.versionToAnnounce(old)
        byHand.stagedSilently(build: 5)
        byHand.userInstalled()
        #expect(byHand.versionToAnnounce(new) == nil)

        let newerByHand = notice()
        _ = newerByHand.versionToAnnounce(old)
        newerByHand.stagedSilently(build: 5)
        #expect(newerByHand.versionToAnnounce(AppVersion(version: "0.1.5", build: 6)) == nil)
        #expect(newerByHand.defaults.object(forKey: UpdateNotice.stagedKey) == nil)
    }

    @MainActor @Test func `Don’t Show Again turns the setting off for good and other clicks leave it on`() {
        let notice = notice()
        let controller = SparkleController(notice: notice)
        #expect(controller.settings.notify && notice.enabled)
        controller.answerNotice(action: "com.apple.UNNotificationDefaultActionIdentifier")
        #expect(controller.settings.notify)
        controller.answerNotice(action: UpdatedNotice.dontShow)
        #expect(!controller.settings.notify && !notice.enabled)
        #expect(!SparkleController(notice: notice).settings.notify)
        _ = notice.versionToAnnounce(old)
        notice.stagedSilently(build: 5)
        #expect(notice.versionToAnnounce(new) == nil)
        controller.setNotify(true)
        #expect(notice.enabled && controller.settings.notify)
    }

    /// 7 Dec: Sparkle reports the relaunch after its install block as an Install and Relaunch, which would drop the notice.
    @MainActor @Test func `an update installed at a quiet moment keeps its notice and one installed from the button does not`() {
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        for byItself in [true, false] {
            let notice = notice()
            _ = notice.versionToAnnounce(old)
            let log = UpdateLog(notice: notice)
            var installs = 0
            log.stage(build: 5) { installs += 1 }
            #expect(log.staged?.build == 5)
            log.installStaged(byItself: byItself)
            log.installStaged(byItself: byItself)
            #expect(installs == 1 && log.staged == nil)
            log.updaterWillRelaunchApplication(updater)
            #expect(notice.versionToAnnounce(new) == (byItself ? "0.1.4" : nil))
        }
    }

    @MainActor @Test func `the end of the cycle that held the update drops its block`() {
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        let log = UpdateLog(notice: notice())
        var installs = 0
        log.stage(build: 5) { installs += 1 }
        log.updater(updater, didFinishUpdateCycleFor: .updatesInBackground, error: nil)
        log.installStaged(byItself: true)
        #expect(log.staged == nil && installs == 0)
    }

    @Test func `the notification names the version`() {
        #expect(UpdatedNotice.title == "Fan Monitor updated")
        #expect(UpdatedNotice.body(version: "0.1.4") == "Version 0.1.4 is installed.")
    }
}
