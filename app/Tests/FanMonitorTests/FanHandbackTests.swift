import Foundation
import Testing
@testable import FanMonitor

/// After Remove: the fans count as back with macOS only when that was read, and a choice of energy mode still
/// waiting is not forgotten.
struct FanHandbackTests {
    @Test func `a fan or Ftst that could not be read is not handed back`() {
        #expect(!FanHandback.Reading(modes: [-1], ftst: -1).handedBack)
        #expect(!FanHandback.Reading(modes: [0, -1], ftst: 0).handedBack)
        #expect(!FanHandback.Reading(modes: [0, 0], ftst: -2).handedBack)
        #expect(!FanHandback.Reading(modes: [0, 0], ftst: 1).handedBack)
        #expect(FanHandback.Reading(modes: [0, 0], ftst: 0).handedBack)
        // No Ftst on this Mac, and a MacBook Air with no fans to hold.
        #expect(FanHandback.Reading(modes: [0, 0], ftst: -1).handedBack)
        #expect(FanHandback.Reading(modes: [], ftst: -1).handedBack)
    }

    @Test func `what could not be read is reported as unread and not as held`() {
        #expect(FanHandback.problem(.init(modes: [-1], ftst: -1)).contains("couldn’t read the fans"))
        #expect(FanHandback.problem(.init(modes: [0, 0], ftst: -2)).contains("couldn’t read the fans"))
        #expect(FanHandback.problem(.init(modes: [0, 1], ftst: -1)).contains("still held"))
        #expect(FanHandback.problem(.init(modes: [0, 0], ftst: 1)).contains("still held"))
    }

    @Test func `fans that could not be counted are not handed back and a Mac without fans is`() {
        let uncounted = FanHandback.reading(count: -1, ftst: -1) { _ in 0 }
        #expect(!uncounted.readable && !uncounted.handedBack)
        #expect(FanHandback.problem(uncounted).contains("couldn’t read the fans"))
        #expect(FanHandback.reading(count: 0, ftst: -1) { _ in 0 }.handedBack)
        let two = FanHandback.reading(count: 2, ftst: 0) { $0 == 1 ? -1 : 0 }
        #expect(two.modes == [0, -1] && two.readable && !two.handedBack)
        #expect(FanHandback.reading(count: 2, ftst: 0) { _ in 0 }.handedBack)
    }

    @Test func `the settings file gives the choices still waiting`() {
        let legacy = ServiceSettings.parse("saved_powermode_ac=1\nprofile_ac=high-power\nsaved_powermode_battery=2\n")
        #expect(legacy.pending == ["battery"])
        let settings = ServiceSettings.parse("saved_powermode_ac=1\nuser_powermode_ac=2\nuser_powermode_battery=7\n")
        #expect(settings.pending == ["ac"])
        #expect(ServiceSettings.parse("user_powermode_battery=0\npending_powermode_battery=1\n").pending == ["battery"])
        #expect(ServiceSettings.parse("user_powermode_battery=0\npending_powermode_battery=0\n").pending.isEmpty)
    }
}
