import Foundation
import Testing
@testable import FanMonitor

@MainActor
struct GuardControllerTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "GuardControllerTests-\(UUID().uuidString)")!
    }

    @Test func `memguard is checked off the main thread and the switches reuse the answer`() async {
        let store = defaults()
        store.set(true, forKey: GuardSettings.stopKey)
        let controller = GuardController(defaults: store, memguardProbe: { !Thread.isMainThread })
        await controller.refresh().value
        #expect(controller.settings.memguard)
        #expect(controller.settings.delegated)
        #expect(!store.bool(forKey: GuardSettings.stopKey))

        controller.set(.warnAll, true)
        #expect(controller.settings.memguard)
        #expect(controller.settings.warnAll)
    }

    @Test func `without memguard the stop switch follows the user`() async {
        let store = defaults()
        let controller = GuardController(defaults: store, memguardProbe: { false })
        await controller.refresh().value
        controller.set(.stopCommands, true)
        #expect(controller.settings.stopCommands)
        #expect(!controller.settings.delegated)
    }
}
