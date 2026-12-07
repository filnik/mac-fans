import Foundation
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

    @Test func `the notification names the version`() {
        #expect(UpdatedNotice.title == "Fan Monitor updated")
        #expect(UpdatedNotice.body(version: "0.1.4") == "Version 0.1.4 is installed.")
    }
}
