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
        func eligible(auto: Bool = true, idle: Bool = true) -> Bool {
            service.canUpdateService(automatically: auto, callIdle: idle, app: app)
        }
        service.service = .init(version: "1.0", build: 9)
        #expect(eligible())
        #expect(!eligible(auto: false))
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
        #expect(!service.canUpdateService(automatically: true, callIdle: true, app: nil))
    }

    @Test func `a manual command the app has just sent holds the automatic update back`() throws {
        let app = AppVersion(version: "1.1", build: 4), now = Samples.now
        var service = try #require(Samples.status(Samples.v2())?.v2)
        service.service = .init(version: "1.0", build: 9)
        /// Sent `seconds` ago; the status file does not show the manual yet.
        func eligible(_ seconds: Double?) -> Bool {
            service.canUpdateService(
                automatically: true, callIdle: true, app: app, manualSent: seconds.map { now.addingTimeInterval(-$0) }, now: now)
        }
        #expect(eligible(nil) && eligible(6) && eligible(3600))
        #expect(!eligible(0) && !eligible(5.9))
        // A clock set back counts the same way: it does not hold the update for hours.
        #expect(!eligible(-5.9) && eligible(-3600))
    }

    @MainActor @Test func `the store remembers when it sent manual and no other command`() {
        let store = MonitorStore(sample: { _ in SMCSample() }, detector: SilentDetector(), client: DaemonClient(path: "/dev/null"),
                                 loadStatus: { _ in nil })
        store.actions.backToProfile()
        store.actions.setKeepAwake(true)
        #expect(store.manualSent == nil)
        store.actions.setManual(40, .choice(.untilSwitchBack))
        #expect(abs(store.manualSent?.timeIntervalSinceNow ?? 60) < 5)
    }
}
