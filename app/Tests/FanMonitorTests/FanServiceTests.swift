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

    @Test func `the settings file gives the profiles and the modes to put back`() {
        let settings = ServiceSettings.parse(
            "profile_ac=low-power\nprofile_battery=aggressive\nkeep_awake=1\nsaved_powermode_ac=0\nsaved_powermode_battery=-1\n")
        #expect(settings.profiles == [.ac: .lowPower, .battery: .aggressive])
        #expect(settings.savedModes == [.ac: 0])
        #expect(ServiceSettings.parse("").savedModes.isEmpty)
        #expect(ServiceSettings.parse("saved_powermode_ac=3\nsaved_powermode_battery=x\nnonsense\n=\n").savedModes.isEmpty)
    }

    @Test func `a saved mode comes back with a profile that sets none`() {
        func commands(_ text: String) -> [String] { ServiceSettings.parse(text).restoreCommands }
        #expect(commands("profile_ac=moderate\nprofile_battery=apple\nsaved_powermode_ac=-1\nsaved_powermode_battery=-1\n").isEmpty)
        #expect(commands("profile_ac=low-power\nprofile_battery=moderate\nsaved_powermode_ac=0\nsaved_powermode_battery=-1\n")
            == ["profile ac apple"])
        #expect(commands("profile_ac=high-power\nprofile_battery=low-power\nsaved_powermode_ac=0\nsaved_powermode_battery=2\n")
            == ["profile ac apple", "profile battery apple"])
        // Low Power found already on: fancurve saved nothing, and the profile stays.
        #expect(commands("profile_ac=low-power\nsaved_powermode_ac=-1\n").isEmpty)
        // A mode fancurve could not put back yet: the same profile again makes it retry.
        #expect(commands("profile_ac=aggressive\nsaved_powermode_ac=1\n") == ["profile ac aggressive"])
    }

    @Test func `remove waits until fancurve has put the energy mode back`() async throws {
        let file = SettingsFile("profile_ac=low-power\nprofile_battery=high-power\nsaved_powermode_ac=0\nsaved_powermode_battery=0\n")
        let daemon = try FakeDaemon { request in
            // fancurve forgets a saved mode once pmset has put it back, a cycle after the command.
            if request == "profile battery apple" {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                    file.write("profile_ac=apple\nprofile_battery=apple\nsaved_powermode_ac=-1\nsaved_powermode_battery=-1\n")
                }
            }
            return "ok"
        }
        let outcome = await EnergyRestore.run(
            client: DaemonClient(path: daemon.path), settings: { file.settings }, limit: .seconds(5), poll: .milliseconds(20))
        #expect(outcome == .restored)
        #expect(daemon.requests == ["profile ac apple", "profile battery apple"])
    }

    @Test func `remove sends nothing when no energy mode was changed`() async throws {
        let daemon = try FakeDaemon { _ in "ok" }
        let outcome = await EnergyRestore.run(
            client: DaemonClient(path: daemon.path), settings: { ServiceSettings.parse("profile_ac=moderate\nsaved_powermode_ac=-1\n") })
        #expect(outcome == .nothingToRestore)
        #expect(daemon.requests.isEmpty)
    }

    @Test func `remove stops when the energy mode does not come back`() async throws {
        let stuck: @Sendable () -> ServiceSettings = { ServiceSettings.parse("profile_ac=low-power\nsaved_powermode_ac=0\n") }
        let accepting = try FakeDaemon { _ in "ok" }
        #expect(await EnergyRestore.run(
            client: DaemonClient(path: accepting.path), settings: stuck, limit: .milliseconds(200), poll: .milliseconds(20)) == .failed)
        let refusing = try FakeDaemon { _ in "error cannot save settings" }
        #expect(await EnergyRestore.run(client: DaemonClient(path: refusing.path), settings: stuck) == .failed)
    }

    @Test func `remove goes on when fancurve is not there to ask`() async {
        let outcome = await EnergyRestore.run(
            client: DaemonClient(path: NSTemporaryDirectory() + "fc-missing.sock"),
            settings: { ServiceSettings.parse("profile_ac=low-power\nsaved_powermode_ac=0\n") })
        #expect(outcome == .unreachable)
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
        // No fans (MacBook Air), or no mode key: nothing to report.
        #expect(await wait(.init(modes: [], ftst: -1)))
        #expect(await wait(.init(modes: [-1], ftst: -1)))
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
        #expect(actions(.enabled) == [.remove])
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
}

private actor ReadCount {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}
