import Foundation
import Testing
@testable import FanMonitor

struct EventNotifierTests {
    private func event(_ seq: Int, _ type: String, _ time: Double = 0) -> StatusV2.Event {
        StatusV2.Event(seq: seq, type: type, time: time == 0 ? Double(seq) * 10 : time)
    }
    private let off = StatusV2.Event.manualOffMaxCooling

    @Test func `notifies once per new seq`() {
        var notifier = EventNotifier()
        #expect(notifier.manualEnded(by: event(3, "profile"), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(4, off), ring: { [] }) == 40)
        #expect(notifier.manualEnded(by: event(4, off), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(4, off), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(5, "max_cooling_off"), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(6, off), ring: { [] }) == 60)
    }

    @Test func `the event already there at launch is not news`() {
        var notifier = EventNotifier()
        #expect(notifier.manualEnded(by: event(9, off), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: nil, ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(9, off), ring: { [] }) == nil)
    }

    @Test func `other events never notify`() {
        var notifier = EventNotifier()
        for (seq, type) in ["profile", "manual_on", "manual_off", "max_cooling_on", "max_cooling_off", "sleep", "wake"].enumerated() {
            #expect(notifier.manualEnded(by: event(seq + 1, type), ring: { [] }) == nil)
        }
    }

    @Test func `no event yet is seq 0 with an empty type`() {
        var notifier = EventNotifier()
        #expect(notifier.manualEnded(by: StatusV2.Event(seq: 0, type: "", time: 0), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(1, "max_cooling_on"), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(2, off), ring: { [] }) == 20)
        #expect(notifier.notified == 2)
    }

    @Test func `a seq already notified before this launch is not notified again`() {
        var notifier = EventNotifier(notified: 7)
        // A restarted daemon shows its last event again.
        #expect(notifier.manualEnded(by: event(7, off), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(7, off), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(8, "max_cooling_off"), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(10, off), ring: { [] }) == 100)
        #expect(notifier.notified == 10)
    }

    @Test func `an event the status file skipped is found in the ring and only once`() {
        var notifier = EventNotifier()
        let ring = [
            EventRecord(time: 30, seq: 3, type: 3, arg: 0), EventRecord(time: 50, seq: 5, type: 3, arg: 0),
            EventRecord(time: 60, seq: 6, type: 5, arg: 0),
        ]
        #expect(notifier.manualEnded(by: event(4, "manual_on"), ring: { ring }) == nil)
        #expect(notifier.manualEnded(by: event(6, "max_cooling_off"), ring: { ring }) == 50)
        #expect(notifier.manualEnded(by: event(6, "max_cooling_off"), ring: { ring }) == nil)
        #expect(notifier.manualEnded(by: event(7, "max_cooling_off"), ring: { ring }) == nil)
    }

    @Test func `a daemon that lost its events and counts from zero notifies again`() {
        var notifier = EventNotifier(notified: 8)
        #expect(notifier.manualEnded(by: event(8, off, 80), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(1, "profile", 200), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: event(2, off, 300), ring: { [] }) == 300)
    }

    @Test func `the notification names max cooling and the profile that takes over`() {
        #expect(MaxCoolingNotice.title == "Max cooling on")
        #expect(MaxCoolingNotice.body(profile: .aggressive)
            == "The chip is working hard, so the fans are at full speed and manual mode is off. Aggressive takes over once it cools.")
    }

    // (10 Dec 2026, review) It says what the panel's card says: never "full speed" when the fans aren't.
    @Test func `the notification says who has the fans when fancurve can't drive them`() {
        let fullSpeed = "The chip is working hard, so the fans are at full speed and manual mode is off. Moderate takes over once it cools."
        #expect(MaxCoolingNotice.body(profile: .moderate, fansBy: nil) == fullSpeed)
        // Held at their maximum the fans stay there once it cools: never Moderate taking over
        #expect(MaxCoolingNotice.body(profile: .moderate, fansBy: .maxHeld)
            == "The chip is working hard, so the fans are at full speed and manual mode is off. They stay there until macOS can take them back.")
        #expect(MaxCoolingNotice.body(profile: .moderate, fansBy: .limits)
            == "The chip is working hard, so manual mode is off. The fans stay with Apple: a fan’s limits look wrong.")
        #expect(MaxCoolingNotice.body(profile: .moderate, fansBy: .nobody)
            == "The chip is working hard, so manual mode is off. No one is driving the fans: macOS can’t take them back. Restart the Mac if this lasts.")
    }
}

struct ManualSpeedTests {
    @Test(arguments: [(0, 1350.0), (50, 3349.5), (60, 3749.4), (100, 5349.0), (140, 5349.0), (-5, 1350.0)])
    func `a percentage is a share of the fan's own range`(percent: Int, rpm: Double) {
        #expect(abs(ManualSpeed.rpm(percent: percent, minimum: 1350, maximum: 5349) - rpm) < 0.001)
    }

    @Test(arguments: [(1350.0, 0), (0.0, 0), (3749.4, 60), (4012.0, 67), (5349.0, 100), (6000.0, 100)])
    func `an rpm maps back to its percentage`(rpm: Double, percent: Int) {
        #expect(ManualSpeed.percent(rpm: rpm, minimum: 1350, maximum: 5349) == percent)
    }

    @Test func `percent and rpm round trip on both fans`() {
        for percent in stride(from: 0, through: 100, by: 5) {
            for maximum in [5349.0, 5777] {
                #expect(ManualSpeed.percent(rpm: ManualSpeed.rpm(percent: percent, minimum: 1350, maximum: maximum), minimum: 1350, maximum: maximum) == percent)
            }
        }
    }

    @Test func `the slider shows the mean of the fans and survives a fan without a range`() {
        #expect(ManualSpeed.percent(of: Samples.smc(manual: true).fans) == 63)
        #expect(ManualSpeed.percent(of: []) == 0)
        #expect(ManualSpeed.percent(rpm: 2000, minimum: 0, maximum: 0) == 0)
    }

    @Test(arguments: [(0.0, 0), (0.62, 60), (0.63, 65), (1.4, 100), (-1.0, 0)])
    func `the slider snaps to steps of 5`(fraction: Double, percent: Int) {
        #expect(ManualSpeed.snapped(fraction) == percent)
    }

    @Test func `a timer shows the shortest choice that covers it`() {
        #expect(ManualDuration.covering(600) == .fifteenMinutes)
        #expect(ManualDuration.covering(3492) == .hour)
        #expect(ManualDuration.covering(7000) == .twoHours)
        #expect(ManualDuration.allCases.map(\.rawValue) == [900, 3600, 7200, 0])
    }
}

struct ProcessQuitTests {
    @Test func `only the user's own processes can be quit`() {
        #expect(ProcessQuit.canQuit(uid: 501, pid: 812, me: 501, myPid: 99))
        #expect(!ProcessQuit.canQuit(uid: 0, pid: 812, me: 501, myPid: 99))
        #expect(!ProcessQuit.canQuit(uid: 502, pid: 812, me: 501, myPid: 99))
        #expect(!ProcessQuit.canQuit(uid: 501, pid: 99, me: 501, myPid: 99))
        #expect(!ProcessQuit.canQuit(uid: 501, pid: 1, me: 501, myPid: 99))
        #expect(!ProcessQuit.canQuit(uid: 501, pid: 0, me: 501, myPid: 99))
        #expect(!ProcessQuit.canQuit(uid: 501, pid: -1, me: 501, myPid: 99))
    }

    @Test func `Quit waits 5 seconds before offering Force Quit`() {
        #expect(ProcessQuit.grace == .seconds(5))
    }

    @MainActor @Test func `quit stops an own process and leaves a system one alone`() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let pid = child.processIdentifier
        func entry(uid: UInt32) -> ProcessEntry {
            ProcessEntry(
                pid: pid, uid: uid, name: "sleep", path: "/bin/sleep", hint: "", watts: 0, cpu: 0, memory: 0,
                sampled: Date.now.timeIntervalSince1970)
        }
        let identity = try #require(ProcessIdentity.capture(of: entry(uid: getuid())))
        #expect(ProcessQuit.isAlive(identity, pid: pid))
        #expect(!ProcessQuit.quit(entry(uid: getuid() + 1), identity: identity, force: true))
        #expect(child.isRunning)
        var reused = identity
        reused.startMicroseconds += 1
        #expect(!ProcessQuit.quit(entry(uid: getuid()), identity: reused, force: true))
        #expect(child.isRunning)
        #expect(ProcessQuit.quit(entry(uid: getuid()), identity: identity, force: false))
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGTERM)
        #expect(!ProcessQuit.isAlive(identity, pid: pid))
    }

    @Test func `the dialogs offer what the design shows`() {
        let tool = ProcessEntry(pid: 812, uid: 501, name: "java", path: "/usr/bin/java", hint: "Gradle daemon", watts: 9.6, cpu: 612, memory: 1)
        let app = ProcessEntry(pid: 813, uid: 501, name: "Xcode", path: "/Applications/Xcode.app/Contents/MacOS/Xcode", hint: "", watts: 1, cpu: 1, memory: 1)
        #expect(QuitSheet(kind: .confirm, process: tool).title == "Quit java (Gradle daemon)?")
        #expect(QuitSheet(kind: .confirm, process: tool).buttons.map(\.title) == ["Quit", "Force Quit", "Cancel"])
        #expect(QuitSheet(kind: .confirm, process: app).message.hasPrefix("Xcode quits as it would with ⌘Q"))
        #expect(QuitSheet(kind: .force, process: tool).buttons.map(\.action) == [.forceQuit, .cancel])
        #expect(QuitSheet(kind: .stuck, process: tool).title == "java (Gradle daemon) is still running")
        #expect(QuitSheet(kind: .stuck, process: tool).buttons.map(\.title) == ["Force Quit", "Keep Waiting"])
    }
}
