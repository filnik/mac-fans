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

    @Test func `remove waits for a call restore and ignores an already confirmed user choice`() async {
        let file = SettingsFile("saved_powermode_ac=1\nuser_powermode_battery=2\n")
        #expect(file.settings.pending == ["ac"])
        let waiter = Task { await ServiceSettings.waitForEnergy(settings: { file.settings }, poll: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(20))
        file.write("saved_powermode_ac=-1\nuser_powermode_battery=2\n")
        #expect(await waiter.value)
        #expect(!(await ServiceSettings.waitForEnergy(settings: { nil }, limit: .milliseconds(20), poll: .milliseconds(5))))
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
            limit: .seconds(5), poll: .milliseconds(10))
        #expect(handedBack.handedBack)
        #expect(await reads.count == 3)
    }

    @Test func `remove reports a fan left in manual and Ftst left at 1`() async {
        func wait(_ reading: FanHandback.Reading) async -> Bool {
            await FanHandback.wait(read: { reading }, limit: .milliseconds(60), poll: .milliseconds(10)).handedBack
        }
        #expect(await !wait(.init(modes: [0, 1], ftst: -1)))
        // M3 and M4 laptops: in automatic, but macOS takes no fan back while Ftst is 1.
        #expect(await !wait(.init(modes: [0, 0], ftst: 1)))
        #expect(await wait(.init(modes: [0, 0], ftst: 0)))
        // No fans (MacBook Air): nothing to report.
        #expect(await wait(.init(modes: [], ftst: -1)))
        // (A fan whose mode could not be read used to pass here, as "no mode key": unknown is not handed back.)
        #expect(await !wait(.init(modes: [-1], ftst: -1)))
        // An SMC that can't be opened: unknown, so it is reported, with its own message.
        let unreadable = FanHandback.Reading(modes: [], ftst: -1, readable: false)
        #expect(await !wait(unreadable))
        #expect(FanHandback.problem(unreadable).contains("couldn’t read the fans"))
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
}

private actor ReadCount {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}
