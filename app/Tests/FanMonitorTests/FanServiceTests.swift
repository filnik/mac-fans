import Foundation
import ServiceManagement
import Testing
@testable import FanMonitor

/// fancurve's settings file as the tests' daemon rewrites it.
private final class SettingsFile: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String

    init(_ text: String) { self.text = text }

    var settings: ServiceSettings { lock.withLock { ServiceSettings.parse(text) } }
    func write(_ text: String) { lock.withLock { self.text = text } }
}

struct FanServiceTests {
    private let statuses: [SMAppService.Status] = [.notRegistered, .enabled, .requiresApproval, .notFound]

    @Test func `each status of the system maps to one state`() {
        let states = statuses.map { ServiceState.make(status: $0, embedded: true, legacy: false) }
        #expect(states == [.notInstalled, .enabled, .needsApproval, .notInstalled])
    }

    @Test func `the service of install sh wins over any status`() {
        for status in statuses { #expect(ServiceState.make(status: status, embedded: true, legacy: true) == .legacy) }
    }

    @Test func `a build without fancurve inside offers nothing`() {
        for status in statuses {
            #expect(ServiceState.make(status: status, embedded: false, legacy: false) == .unavailable)
            #expect(ServiceState.make(status: status, embedded: false, legacy: true) == .unavailable)
        }
        #expect(ServiceModel.make(state: .unavailable, running: true) == .hidden)
    }

    @Test func `the legacy install is the plist of install sh`() {
        var asked: [String] = []
        #expect(FanService.isLegacy { asked.append($0); return true })
        #expect(asked == ["/Library/LaunchDaemons/dev.neednerd.fancurve.plist"])
        #expect(!FanService.isLegacy { _ in false })
    }

    @Test func `fancurve is inside when its plist is where SMAppService looks`() {
        let bundle = URL(fileURLWithPath: "/Applications/Fan Monitor.app")
        let plist = "/Applications/Fan Monitor.app/Contents/Library/LaunchDaemons/dev.neednerd.fancurve.plist"
        #expect(FanService.isEmbedded(in: bundle) { $0 == plist })
        #expect(!FanService.isEmbedded(in: bundle) { _ in false })
    }

    @Test func `installs only from the Applications folder`() {
        #expect(FanService.canInstall(from: URL(fileURLWithPath: "/Applications/Fan Monitor.app")))
        #expect(FanService.canInstall(from: URL(fileURLWithPath: "/Applications/Utilities/Fan Monitor.app")))
        #expect(!FanService.canInstall(from: URL(fileURLWithPath: "/Volumes/Fan Monitor/Fan Monitor.app")))
        #expect(!FanService.canInstall(from: URL(fileURLWithPath: "/Users/me/Downloads/Fan Monitor.app")))
        #expect(!FanService.canInstall(from: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/y/d/Fan Monitor.app")))
        #expect(!FanService.canInstall(from: URL(fileURLWithPath: "/Applications/../Users/me/Fan Monitor.app")))
    }

    @Test func removeWaitsForSavedGuardModesOnBothSources() async {
        let file = SettingsFile("""
            saved_powermode_ac=-1
            lid_saved_powermode_ac=-1
            lid_guard_saved_powermode_ac=0
            lid_guard_saved_powermode_battery=1
            user_powermode_battery=2
            """)
        #expect(file.settings.pending == ["ac", "battery"])
        let limit = Duration.milliseconds(15)
        #expect(await ServiceSettings.waitForEnergy(settings: { file.settings }, limit: limit, poll: .milliseconds(5)) == false)
        file.write("lid_guard_saved_powermode_ac=-1\nlid_guard_saved_powermode_battery=-1\n")
        #expect(await ServiceSettings.waitForEnergy(settings: { file.settings }, limit: limit, poll: .milliseconds(5)))
    }

    @Test func `remove waits for a call restore and ignores an already confirmed user choice`() async {
        let file = SettingsFile("saved_powermode_ac=1\nuser_powermode_battery=2\n")
        #expect(file.settings.pending == ["ac"])
        let waiter = Task { await ServiceSettings.waitForEnergy(settings: { file.settings }, poll: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(20))
        file.write("saved_powermode_ac=-1\nuser_powermode_battery=2\n")
        #expect(await waiter.value)
        #expect(!(await ServiceSettings.waitForEnergy(settings: { nil }, limit: .milliseconds(20), poll: .milliseconds(5))))
    }

    @Test(arguments: ["ac", "battery"])
    func removeRecognizesSavedModesInRestoreOrder(source: String) {
        var fields = ["saved_powermode_\(source)": "2", "lid_saved_powermode_\(source)": "1",
                      "lid_guard_saved_powermode_\(source)": "0"]
        #expect(ServiceSettings.savedMode(for: source, fields: fields) == 2)
        fields["profile_\(source)"] = "high-power"
        #expect(ServiceSettings.savedMode(for: source, fields: fields) == 1)
        fields["lid_saved_powermode_\(source)"] = "-1"
        #expect(ServiceSettings.savedMode(for: source, fields: fields) == 0)
    }

    @Test func `a settings file that is not there is the defaults and one that cannot be read is not`() throws {
        let folder = NSTemporaryDirectory() + "fc-settings-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        #expect(ServiceSettings.load(from: folder + "/settings") == ServiceSettings())
        try "profile_ac=apple\nsaved_powermode_ac=0\n".write(toFile: folder + "/settings", atomically: true, encoding: .utf8)
        #expect(ServiceSettings.load(from: folder + "/settings")?.pending == ["ac"])
        // A folder in its place, and a file past any settings file's size.
        #expect(ServiceSettings.load(from: folder) == nil)
        try String(repeating: "x", count: 5000).write(toFile: folder + "/long", atomically: true, encoding: .utf8)
        #expect(ServiceSettings.load(from: folder + "/long") == nil)
    }

    @Test func `remove waits for fancurve to hand the fans back to macOS`() async {
        let reads = ReadCount()
        let handedBack = await FanHandback.wait(
            read: { await reads.next() < 3 ? .init(modes: [1, 1], ftst: -1) : .init(modes: [0, 0], ftst: -1) },
            limit: .seconds(20), poll: .milliseconds(10))
        #expect(FanHandback.provenBack(handedBack))
        #expect(await reads.count == 3)
    }

    // (review 13) The wait ends only on proof (`provenBack`), the rule Remove, Update and Repair report by. An Ftst that
    // fails to read (-2) is none: a daemon that reads it so can't clear Ftst either, and holds the fans in manual at
    // maximum. With nothing but -2 the wait runs to its limit, and Remove can't tell who has the fans
    @Test func `an unread Ftst alone never ends the wait`() async {
        let reads = ReadCount()
        let start = ContinuousClock.now
        let last = await FanHandback.wait(
            read: { _ = await reads.next(); return .init(modes: [0, 0], ftst: -2) }, limit: .milliseconds(200), poll: .milliseconds(10))
        #expect(ContinuousClock.now - start >= .milliseconds(200))
        #expect(last == .init(modes: [0, 0], ftst: -2) && !FanHandback.provenBack(last))
        #expect(FanHandback.proven(last) == .unknown && FanHandback.proven(last).fact == "Can’t tell who has the fans.")
        #expect(FanHandback.problem(last) == "Removed. Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts.")
    }

    // (review 13) Each -2 leaves the decision to the next read: here the fifth, which reads Ftst at 0
    @Test func `unread Ftst readings then Ftst at 0 end the wait at the 0, back`() async {
        let reads = ReadCount()
        let last = await FanHandback.wait(
            read: { await reads.next() < 5 ? .init(modes: [0, 0], ftst: -2) : .init(modes: [0, 0], ftst: 0) },
            limit: .seconds(30), poll: .milliseconds(10))
        #expect(last == .init(modes: [0, 0], ftst: 0) && FanHandback.provenBack(last))
        #expect(await reads.count == 5)
    }

    // Proof at the first read ends the wait there: Ftst at 0 or absent, or no fans, Ftst read or not
    @Test func `Ftst at 0 or absent and a Mac without fans end the wait at once`() async {
        for reading in [FanHandback.Reading(modes: [0, 0], ftst: -1), .init(modes: [0, 3], ftst: 0), .init(modes: [], ftst: -1),
                        .init(modes: [], ftst: -2)] {
            let reads = ReadCount()
            let last = await FanHandback.wait(read: { _ = await reads.next(); return reading }, limit: .seconds(30), poll: .milliseconds(10))
            #expect(last == reading && FanHandback.provenBack(last), "\(reading)")
            #expect(await reads.count == 1, "\(reading)")
        }
    }

    // (review 12) fancurve could not clear Ftst and holds the fans in manual at maximum: an unread Ftst changes nothing
    // about a fan in manual, in the outcome too
    @Test func `fans in manual with an unread Ftst stay in manual in the outcome`() async {
        let last = await FanHandback.wait(read: { .init(modes: [1, 1], ftst: -2) }, limit: .milliseconds(50), poll: .milliseconds(10))
        #expect(last == .init(modes: [1, 1], ftst: -2) && !FanHandback.provenBack(last))
        #expect(FanHandback.proven(last) == .manual(every: true))
        #expect(FanHandback.problem(last).hasPrefix("Removed. The fans are set manually: by another app, or left by fancurve."))
    }

    // (review 13) Remove without a fresh status: a fancurve alive with a stale one (just woken, just started by launchd)
    // still hands the fans back, so the same wait, for 10 s; with a fresh status the whole stop, 95 s
    @Test func `removeLimit: 10 s when fancurve's status isn't fresh, 95 s when it is`() {
        #expect(FanHandback.removeLimit(running: false) == .seconds(10))
        #expect(FanHandback.removeLimit(running: true) == .seconds(95) && FanHandback.stopLimit == .seconds(95))
    }

    // (review 13, ML-08) Cancelled, the wait returns what it read last: no read after read with the sleep swallowed
    @Test func `a cancelled wait ends without reading again`() async {
        let reads = ReadCount()
        let waiting = Task {
            await FanHandback.wait(read: { _ = await reads.next(); return .init(modes: [0, 0], ftst: 1) }, limit: .seconds(60), poll: .seconds(5))
        }
        waiting.cancel()
        let last = await waiting.value
        #expect(last == .init(modes: [0, 0], ftst: 1))
        #expect(await reads.count <= 2)
    }

    @Test func `remove reports a fan left in manual and Ftst left at 1`() async {
        func wait(_ reading: FanHandback.Reading) async -> Bool {
            FanHandback.provenBack(await FanHandback.wait(read: { reading }, limit: .milliseconds(60), poll: .milliseconds(10)))
        }
        #expect(await !wait(.init(modes: [0, 1], ftst: -1)))
        // M3 and M4 laptops: in automatic, but macOS takes no fan back while Ftst is 1.
        #expect(await !wait(.init(modes: [0, 0], ftst: 1)))
        #expect(await wait(.init(modes: [0, 0], ftst: 0)))
        // No fans (MacBook Air): nothing to report, Ftst read or not.
        #expect(await wait(.init(modes: [], ftst: -1)))
        let fanless = FanHandback.Reading(modes: [], ftst: -2)
        #expect(await wait(fanless) && FanHandback.proven(fanless) == .noFans)
        // (A fan whose mode could not be read used to pass here, as "no mode key": unknown is not handed back.)
        #expect(await !wait(.init(modes: [-1], ftst: -1)))
        // An SMC that can't be opened: unknown, so it is reported, with its own message.
        let unreadable = FanHandback.Reading(modes: [], ftst: -1, readable: false)
        #expect(await !wait(unreadable))
        #expect(FanHandback.problem(unreadable) == "Removed. Can’t tell who has the fans. Restart the Mac: macOS takes the fans back when it starts.")
    }

    // (review 11) Approved in System Settings while the panel is open: the note of an Update or Repair that ended
    // waiting for the approval (the one problem without the report) goes with the wait; any other problem stays.
    // (review 12) Whatever the state read before: an approval that lands between the step's last read and its end
    // (`finish`, which applies the same rule) ends the note too, not only one the panel's refresh sees change
    @Test func `the approval note ends once the service no longer waits for approval`() {
        #expect(ServiceController.endsApprovalNote(reportsProblem: false, fresh: .enabled))
        #expect(ServiceController.endsApprovalNote(reportsProblem: false, fresh: .notInstalled))
        #expect(!ServiceController.endsApprovalNote(reportsProblem: false, fresh: .needsApproval))
        #expect(!ServiceController.endsApprovalNote(reportsProblem: true, fresh: .enabled))
        #expect(!ServiceController.endsApprovalNote(reportsProblem: true, fresh: .notInstalled))
        // and with the note gone the section is the running service's, with no report to offer
        let running = ServiceModel.make(state: .enabled, running: true, problem: nil, report: true)
        #expect(running.title == "Running" && running.note == "Starts with the Mac. Remove gives the fans back to macOS." && !running.report)
    }

    @Test func `each state offers its own buttons`() {
        func actions(_ state: ServiceState, running: Bool = false) -> [ServiceModel.Action] {
            ServiceModel.make(state: state, running: running).buttons.map(\.action)
        }
        #expect(actions(.notInstalled) == [.install])
        #expect(actions(.needsApproval) == [.openLoginItems, .remove])
        #expect(actions(.enabled, running: true) == [.remove])
        #expect(actions(.enabled) == [.repair, .remove])
        #expect(actions(.legacy, running: true).isEmpty)
        #expect(actions(.legacy).isEmpty)
    }

    @Test func `the status says running only when fancurve answers`() {
        #expect(ServiceModel.make(state: .enabled, running: true).title == "Running")
        #expect(ServiceModel.make(state: .enabled, running: true).healthy)
        #expect(ServiceModel.make(state: .enabled, running: false).title == "Installed, not running")
        #expect(!ServiceModel.make(state: .enabled, running: false).healthy)
        #expect(ServiceModel.make(state: .needsApproval, running: false).title == "Waiting for approval")
        #expect(ServiceModel.make(state: .notInstalled, running: false).title == "Not installed")
        #expect(ServiceModel.make(state: .legacy, running: true).note.contains("sudo ./uninstall.sh"))
    }

    @Test func `the footer offers the set up until the service is allowed`() {
        #expect(ServiceModel.make(state: .notInstalled, running: false).needsSetup)
        #expect(ServiceModel.make(state: .needsApproval, running: false).needsSetup)
        #expect(!ServiceModel.make(state: .enabled, running: false).needsSetup)
        #expect(!ServiceModel.make(state: .legacy, running: false).needsSetup)
        #expect(!ServiceModel.make(state: .notInstalled, running: false, activity: .installing).needsSetup)
    }

    @Test func `while working the buttons are off and a problem takes the note`() {
        let removing = ServiceModel.make(state: .enabled, running: true, activity: .removing)
        #expect(removing.busy)
        #expect(removing.title == "Removing…")
        #expect(ServiceModel.make(state: .notInstalled, running: false, activity: .installing).title == "Installing…")
        #expect(ServiceModel.make(state: .enabled, running: true, problem: "Try again.").note == "Try again.")
    }

    @Test func `after the removal the row says it waits for macOS to take the fans back`() {
        let removing = ServiceModel.make(state: .enabled, running: true, activity: .removing)
        let handingBack = ServiceModel.make(state: .enabled, running: true, activity: .handingBack)
        #expect(handingBack.busy)
        #expect(handingBack.title == "Removing…")
        #expect(handingBack.note.contains("macOS to take the fans back"))
        #expect(removing.note != handingBack.note)
    }

    @Test func `a leftover power history keeps the not installed note and links to the cleanup FAQ`() throws {
        let removed = ServiceModel.make(state: .notInstalled, running: false, powerHistoryRemains: true)
        let plain = ServiceModel.make(state: .notInstalled, running: false)
        #expect(removed.title == "Not installed")
        #expect(removed.note == plain.note)
        #expect(removed.buttons == plain.buttons)
        #expect(!removed.report)
        let detail = try #require(removed.powerHistoryNote)
        #expect(String(detail.characters) == "Power history is still on this Mac. See how to delete everything.")
        #expect(detail.runs.compactMap(\.link).map(\.absoluteString) == [
            "https://github.com/filnik/mac-fans/blob/main/docs/FAQ.md#how-do-i-uninstall-everything"
        ])
        #expect(plain.powerHistoryNote == nil)
        #expect(ServiceModel.make(state: .enabled, running: false, powerHistoryRemains: true).powerHistoryNote == nil)
    }
}

private actor ReadCount {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}
