import Foundation
import Testing
@testable import FanMonitor

/// After Remove, Update and Repair: the fans count as back with macOS only on proof (`FanHandback.provenBack`, the
/// wait's rule too: `FanHandback.wait`, in FanServiceTests), never on an `Ftst` that fails to read (-2), which the panel
/// still shows as Apple's; and a choice of energy mode still waiting is not forgotten.
struct FanHandbackTests {
    // (review 11) One rule for the wait and for what Remove, Update and Repair report, (review 13) only proof
    // (`provenBack`): a fan that could not be read is not back, nor every fan on automatic with an Ftst that fails to
    // read (-2), never proof of 0. On the panel that reading alarms nobody (`owner`)
    @Test func `a fan that could not be read is not back with macOS and an unread Ftst is no proof but no alarm`() {
        func back(_ modes: [Int32], _ ftst: Int32) -> Bool { FanHandback.provenBack(.init(modes: modes, ftst: ftst)) }
        #expect(!back([-1], -1))
        #expect(!back([0, -1], 0))
        #expect(!back([0, 0], -2) && !back([3, 3], -2) && FanHandback.owner(.init(modes: [0, 0], ftst: -2)) == .apple)
        #expect(!back([0, 0], 1))
        #expect(back([0, 0], 0))
        // No Ftst on this Mac, and a MacBook Air with no fans to hold, Ftst read or not.
        #expect(back([0, 0], -1))
        #expect(back([], -1) && back([], -2))
        // (10 Dec 2026) raw mode 3: automatic, macOS holds the fan
        #expect(back([3, 0], 0) && !back([3, 1], 0))
    }

    // (review 11) Not held only at Ftst 0, absent (-1) or unread (-2): a value it never has proves nothing, so it is
    // not Apple's; a fan in manual is still told as such
    @Test func `an Ftst value other than 0 1 -1 and -2 cannot tell who has the fans`() {
        func owner(_ modes: [Int32], _ ftst: Int32) -> FanHandback.Owner { FanHandback.owner(.init(modes: modes, ftst: ftst)) }
        #expect(owner([0, 0], 2) == .unknown && owner([3, 3], 2) == .unknown && owner([0, 3], 255) == .unknown)
        #expect(owner([0, 0], -3) == .unknown && !owner([0, 0], 2).isBack)
        #expect(owner([1, 0], 2) == .manual(every: false) && owner([1, 1], 2) == .manual(every: true))
        #expect(FanHandback.problem(.init(modes: [0, 0], ftst: 2))
            == "Removed. Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts.")
    }

    @Test func `what could not be read is reported as unread and not as held`() {
        let unread = "Removed. Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts."
        #expect(FanHandback.problem(.init(modes: [-1], ftst: -1)) == unread)
        #expect(FanHandback.problem(.init(modes: [3, -1], ftst: 0)) == unread)
        // (review 13) every fan on automatic with Ftst unread: Apple's on the panel, but no proof after Remove
        #expect(FanHandback.problem(.init(modes: [0, 3], ftst: -2)) == unread)
        #expect(FanHandback.problem(.init(modes: [0, 1], ftst: -1)).hasPrefix("Removed. A fan is set manually: by another app, or left by fancurve."))
    }

    /// (review 6) One reading, one answer: the panel's card and Settings (`problem`) say the same. (review 9) With
    /// fancurve not running nobody can tell whether a fan is driven (another app holds them as fancurve does): never
    /// "nobody", never an alarm on a key that reads oddly.
    @Test func `who has the fans: apple only on proof, held only with Ftst at 1, never nobody`() {
        func owner(_ modes: [Int32], _ ftst: Int32, fans: Int? = nil) -> FanHandback.Owner {
            FanHandback.owner(.init(modes: modes, ftst: ftst), fans: fans)
        }
        #expect(owner([0, 3], 0) == .apple && owner([0, 0], -1) == .apple && owner([0, 0], 0, fans: 2) == .apple)
        // An Ftst that fails to read is no alarm: not 1 (review 11: one that reads what it never has is unknown)
        #expect(owner([0, 0], -2) == .apple && owner([0, 0], 2) == .unknown)
        // Stats on an M3 or M4: fan 1 custom, fan 2 automatic, Ftst 1; (review 10) "a fan" unless every one
        #expect(owner([1, 0], 1) == .manual(every: false) && owner([1, 3], 1) == .manual(every: false) && owner([1, 0], 0) == .manual(every: false))
        #expect(owner([1, 1], 1) == .manual(every: true) && owner([1], -1) == .manual(every: true) && owner([1, 3], -2) == .manual(every: false))
        // (review 10) held only once macOS has let a fan go (mode 0); every fan in mode 3 is macOS's, for now
        #expect(owner([0, 0], 1) == .held && owner([0, 3], 1, fans: 2) == .held && owner([3, 3], 1) == .macOS && owner([3, 3], -2) == .apple)
        // Nothing proves who has them: never Apple
        #expect(owner([], -1, fans: 2) == .unknown && owner([0, 0], 0, fans: 3) == .unknown && owner([0, -1], 0) == .unknown)
        #expect(owner([0, 2], 0) == .unknown && owner([1, -1], 1) == .unknown && owner([0], 1, fans: 2) == .unknown)
        #expect(FanHandback.owner(.init(modes: [], ftst: 0, readable: false)) == .unknown)
        // A Mac without fans when the SMC counts none, and the sample too when there is one (review 10: Settings has none)
        #expect(owner([], -1, fans: 0) == .noFans && owner([], -1, fans: 2) == .unknown && owner([0, 0], 0, fans: 0) == .unknown)
        #expect(owner([], -2) == .noFans && FanHandback.owner(.init(modes: [], ftst: -1, readable: false), fans: 0) == .unknown)
        // and both are back with macOS as the panel tells it; (review 13) after a stop only the fanless one is proven
        #expect(owner([], -2).isBack && owner([0, 0], -2).isBack && !owner([3, 3], 1).isBack && !owner([0, 0], 1).isBack)
    }

    // (review 13) After Remove, Update and Repair the owner is `owner`'s but for Apple's only because Ftst failed to read
    // (-2): that proves nothing, so who has the fans can't be told. Every other reading keeps its owner
    @Test func `after a stop an unread Ftst is not Apple's and every other owner stays`() {
        func proven(_ modes: [Int32], _ ftst: Int32) -> FanHandback.Owner { FanHandback.proven(.init(modes: modes, ftst: ftst)) }
        #expect(proven([0, 0], -2) == .unknown && proven([3, 3], -2) == .unknown && proven([0, 3], -2) == .unknown)
        #expect(proven([1, 1], -2) == .manual(every: true) && proven([1, 3], -2) == .manual(every: false) && proven([], -2) == .noFans)
        for (modes, ftst) in [([0, 0], 0), ([0, 3], -1), ([0, 0], 1), ([3, 3], 1), ([1, 0], 0), ([-1], -1), ([0, 0], 2), ([], -1)]
            as [([Int32], Int32)] {
            let reading = FanHandback.Reading(modes: modes, ftst: ftst)
            #expect(FanHandback.proven(reading) == FanHandback.owner(reading), "\(modes) \(ftst)")
        }
        #expect(FanHandback.proven(.init(modes: [0, 0], ftst: -2, readable: false)) == .unknown)
    }

    // (review 7) After Remove no service of ours holds the fans: whoever does, a restart gives them back to macOS.
    // (review 12) A fan in manual, or one let go while Ftst is set, may be another app's: the panel's advice, after
    // Remove too; macOS's for now and what can't be told keep the plain restart
    @Test func `after remove every owner but apple is told when to restart the mac`() {
        let restart = "Restart the Mac: macOS takes the fans back when it starts."
        let yours = "If no app of yours is running the fans, restart the Mac: macOS takes the fans back when it starts."
        #expect(FanHandback.problem(.init(modes: [1, 0], ftst: -1)) == "Removed. A fan is set manually: by another app, or left by fancurve. " + yours)
        #expect(FanHandback.problem(.init(modes: [1, 1], ftst: 1)) == "Removed. The fans are set manually: by another app, or left by fancurve. " + yours)
        #expect(FanHandback.problem(.init(modes: [0, 3], ftst: 1)) == "Removed. macOS can’t take the fans back right now: something holds them. " + yours)
        // (review 10) macOS's for now: nobody will clear Ftst, so it may let go of them
        #expect(FanHandback.problem(.init(modes: [3, 3], ftst: 1)) == "Removed. macOS drives the fans for now. " + restart)
        #expect(FanHandback.problem(.init(modes: [3, -1], ftst: 0)) == "Removed. Can’t tell who has the fans. " + restart)
        // The panel allows for another app holding them
        #expect(FanHandback.Owner.manual(every: true).sentence() == "The fans are set manually: by another app, or left by fancurve. " + yours)
        #expect(FanHandback.Owner.macOS.sentence() == "macOS drives the fans for now.")
        #expect(FanHandback.Owner.held.sentence() == "macOS can’t take the fans back right now: something holds them. " + yours)
        #expect(FanHandback.Owner.unknown.sentence() == "Can’t tell who has the fans. If they stay at a fixed speed, restart the Mac.")
        #expect(FanHandback.Owner.apple.sentence(afterRemove: true) == "Apple controls the fans.")
    }

    // (review 7) A failed Update or Repair with the fans not back: who has them, then why, never Remove's "Removed."
    // (review 8) macOS's text goes last, so nothing is put after its own punctuation. (review 12) The panel's advice
    // for a fan in manual or let go, as after Remove; the plain restart for macOS's for now
    @MainActor @Test func `a failed reinstall says who has the fans and why`() {
        let held = FanHandback.Reading(modes: [1, 3], ftst: 1)
        let yours = "If no app of yours is running the fans, restart the Mac: macOS takes the fans back when it starts."
        let manual = "A fan is set manually: by another app, or left by fancurve. "
        #expect(ServiceController.reinstallFailed(nil, held: held, notRemoved: false, state: .notInstalled)
            == manual + yours + " macOS did not register the fan service.")
        let error = "The operation couldn’t be completed. (SMAppServiceErrorDomain error 1.)"
        let failed = ServiceController.reinstallFailed(error, held: .init(modes: [0, 0], ftst: 1), notRemoved: false, state: .notInstalled)
        #expect(failed == "macOS can’t take the fans back right now: something holds them. " + yours + " macOS did not register the fan service: " + error)
        #expect(ServiceController.reinstallFailed(nil, held: .init(modes: [3, 3], ftst: 1), notRemoved: false, state: .notInstalled)
            == "macOS drives the fans for now. Restart the Mac: macOS takes the fans back when it starts. macOS did not register the fan service.")
        #expect(!failed.contains(".).") && failed.hasSuffix("error 1.)"))
        #expect(ServiceController.reinstallFailed("Busy", held: nil, notRemoved: true, state: .enabled) == "macOS did not remove the fan service: Busy")
        // (review 13) every fan on automatic with Ftst unread is no proof: who has the fans can't be told
        let unread = FanHandback.Reading(modes: [0, 0], ftst: -2)
        #expect(ServiceController.reinstallFailed(nil, held: unread, notRemoved: false, state: .notInstalled)
            == "Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts. macOS did not register the fan service.")
        #expect(ServiceController.reinstallFailed(nil, held: unread, notRemoved: false, state: .needsApproval)
            == "The fan service waits for approval in Login Items: approving it gives the fans to the new fancurve. Can’t tell who has the fans.")
        #expect(ServiceController.reinstallFailed(nil, held: nil, notRemoved: false, state: .notInstalled) == "macOS did not register the fan service.")
    }

    @Test func `fans that could not be counted are not handed back and a Mac without fans is`() {
        let uncounted = FanHandback.reading(count: -1, ftst: -1) { _ in 0 }
        #expect(!uncounted.readable && !FanHandback.provenBack(uncounted))
        #expect(FanHandback.problem(uncounted) == "Removed. Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts.")
        #expect(FanHandback.provenBack(FanHandback.reading(count: 0, ftst: -1) { _ in 0 }))
        let two = FanHandback.reading(count: 2, ftst: 0) { $0 == 1 ? -1 : 0 }
        #expect(two.modes == [0, -1] && two.readable && !FanHandback.provenBack(two))
        #expect(FanHandback.provenBack(FanHandback.reading(count: 2, ftst: 0) { _ in 0 }))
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
