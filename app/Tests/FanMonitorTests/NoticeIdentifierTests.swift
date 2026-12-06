import Foundation
import Testing
@testable import FanMonitor

struct NoticeIdentifierTests {
    @Test func `notices reuse at most ten identifiers, so Notification Center keeps at most ten`() {
        let defaults = UserDefaults(suiteName: "NoticeIdentifierTests-\(UUID().uuidString)")!
        let identifiers = (0..<25).map { _ in MaxCoolingNotice.nextIdentifier(defaults) }
        #expect(Set(identifiers).count == MaxCoolingNotice.kept)
        #expect(identifiers[0] == identifiers[MaxCoolingNotice.kept])
        defaults.set(-7, forKey: MaxCoolingNotice.slotKey)
        #expect(MaxCoolingNotice.nextIdentifier(defaults).hasPrefix("notice-"))
        #expect(Set(identifiers + [MaxCoolingNotice.nextIdentifier(defaults)]).count == MaxCoolingNotice.kept)
    }
}
