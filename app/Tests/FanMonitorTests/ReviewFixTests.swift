import Foundation
import Testing
@testable import FanMonitor

struct ProcessIdentityTests {
    private let entry = ProcessEntry(
        pid: 812, uid: 501, name: "java", path: "/usr/bin/java", hint: "", watts: 1, cpu: 1, memory: 1, sampled: 1_764_000_100)
    private let identity = ProcessIdentity(startSeconds: 1_764_000_000, startMicroseconds: 250, uid: 501, name: "java")

    @Test func `the same start time and name is still the process`() {
        #expect(identity.isStillAt(812) { _ in identity })
        #expect(ProcessIdentity.capture(of: entry) { _ in identity } == identity)
        #expect(ProcessQuit.isAlive(identity, pid: 812) { _ in identity })
    }

    private func changed(_ change: (inout ProcessIdentity) -> Void) -> ProcessIdentity {
        var copy = identity
        change(&copy)
        return copy
    }

    @Test func `a pid that started later is another process`() {
        let later = changed { $0.startMicroseconds += 1 }
        let minutes = changed { $0.startSeconds += 40 }
        let renamed = changed { $0.name = "Safari" }
        #expect(!identity.isStillAt(812) { _ in later })
        #expect(!ProcessQuit.isAlive(identity, pid: 812) { _ in minutes })
        #expect(!identity.isStillAt(812) { _ in renamed })
    }

    @Test func `a pid reused within a second of the sample by a process with another name is not captured`() {
        // The list's time has one decimal, so a start up to a second after it is accepted: the name tells them apart.
        let soon = changed { ($0.startSeconds, $0.startMicroseconds) = (1_764_000_100, 500_000) }
        let other = changed { ($0.startSeconds, $0.startMicroseconds, $0.name) = (1_764_000_100, 500_000, "Safari") }
        #expect(ProcessIdentity.capture(of: entry) { _ in soon } == soon)
        #expect(ProcessIdentity.capture(of: entry) { _ in other } == nil)
    }

    @Test func `the listed name is the kernel's cut at 32 bytes and Claude Code keeps its prefix`() {
        func listed(_ name: String, kernel: String) -> Bool { changed { $0.name = kernel }.isListed(as: name) }
        #expect(listed("java", kernel: "java") && !listed("java", kernel: "jav") && !listed("jav", kernel: "java"))
        #expect(listed("Claude Code 2.1.334", kernel: "2.1.334") && !listed("Claude Code 2.1.334", kernel: "2.1.335"))
        // A name longer than the kernel keeps: both sides are cut where proc_name cuts.
        let long = "com.apple.WebKit.WebContent.Development"
        #expect(listed(long, kernel: String(long.prefix(32))) && listed(String(long.prefix(32)), kernel: String(long.prefix(32))))
        #expect(!listed(long, kernel: String(long.prefix(31))))
        // Eleven three-byte characters: the kernel keeps ten and two bytes, which the list shows as "??".
        let ten = String(repeating: "\u{65E5}", count: 10)
        #expect(listed(ten + "??", kernel: ten + "\u{FFFD}") && !listed("x" + ten, kernel: ten + "\u{FFFD}"))
    }

    @Test func `a pid that is gone or belongs to another user is not captured`() {
        let root = changed { $0.uid = 0 }
        #expect(!identity.isStillAt(812) { _ in nil })
        #expect(!ProcessQuit.isAlive(identity, pid: 812) { _ in nil })
        #expect(ProcessIdentity.capture(of: entry) { _ in nil } == nil)
        #expect(ProcessIdentity.capture(of: entry) { _ in root } == nil)
    }

    @Test func `the kernel knows this process`() throws {
        let me = try #require(ProcessIdentity.current(getpid()))
        #expect(me.uid == getuid() && me.startSeconds > 0 && !me.name.isEmpty)
        #expect(ProcessIdentity.current(getpid()) == me)
        #expect(ProcessIdentity.current(Int32.max) == nil)
    }
}

struct PowerNapModelTests {
    private func model(_ changes: [String: Any] = [:]) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2(changes)), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now,
            calendar: Samples.utc)
    }

    private let suspended: [String: Any] = [
        "dark": true, "profile": "apple", "profile_ac": "apple",
        "manual": ["active": true, "percent": 60, "until": NSNull()],
    ]

    @Test func `manual is not shown as active while Power Nap suspends it`() throws {
        let status = try #require(Samples.status(Samples.v2(suspended)))
        #expect(status.v2?.dark == true && status.manual == nil && status.manualSuspended)
        let model = model(suspended)
        #expect(model.card.icon != .hand && model.card.button == nil)
        #expect(model.card.title == "fancurve holds the fans at 4,000 rpm")
        #expect(model.card.detail.hasSuffix("Manual resumes when the Mac wakes up fully."))
        #expect(!model.menu.hand && model.menu.tone == .orange)
        #expect(!model.hand.isManual && !model.profile.paused)
    }

    @Test func `Power Nap without manual mode adds no line and a full wake shows manual again`() {
        var changes = suspended
        changes["manual"] = ["active": false, "percent": 0, "until": NSNull()]
        #expect(!model(changes).card.detail.contains("Manual resumes"))
        changes["manual"] = suspended["manual"]
        changes["dark"] = false
        let awake = model(changes)
        #expect(awake.card.title == "Manual: both fans at 60%" && awake.hand.isManual)
        changes["dark"] = nil
        #expect(model(changes).hand.isManual)
    }
}

struct DefaultsAndTextsTests {
    @Test func `the battery profile defaults to Moderate like the daemon's`() {
        #expect(SettingsModel().battery == .moderate)
        let model = PanelModel.make(status: nil, smc: SMCSample(), fallbackCurve: .standard, now: Samples.now)
        #expect(model.settings.battery == .moderate && model.settings.ac == .moderate)
    }

    @Test(arguments: [
        ("powermode 1 not in effect on ac", "macOS did not apply the energy mode."),
        ("powermode 2 not in effect on battery", "macOS did not apply the energy mode."),
        ("no powermode for ac", "This Mac does not report an energy mode for this power source."),
        ("no powermode for battery", "This Mac does not report an energy mode for this power source."),
        ("pmset -g custom failed", "Could not read or change the energy mode (pmset)."),
        ("pmset timed out", "Could not read or change the energy mode (pmset)."),
        ("cannot save settings", "fancurve could not save its settings."),
        ("something new", "Energy mode: something new"),
    ])
    func `each energy mode error says what happened`(error: String, text: String) {
        #expect(EnergyModeError.message(error) == text)
    }

    @Test func `the energy mode error reaches the profile text and the settings note`() {
        let status = Samples.status(Samples.v2([
            "profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0, "curve_level": 0,
            "target_rpm": 0, "energy_mode": ["ac": 0, "battery": 0, "error": "pmset timed out"],
        ]))
        let model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(model.profile.text == "Could not read or change the energy mode (pmset).")
        #expect(model.settings.energyError == "Could not read or change the energy mode (pmset).")
    }

    @Test func `the refusal during max cooling is true with any profile`() {
        let emergency = DaemonClient.notice(for: DaemonClient.Failure.refused("max-cooling"), emergencyOn: 105)
        #expect(emergency == "Not available while the chip is at 105 °C or more.")
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("bad value"), emergencyOn: 105) == "fancurve refused: bad value")
        #expect(DaemonClient.notice(for: DaemonClient.Failure.unavailable, emergencyOn: 105) == "fancurve didn’t answer")
    }
}

struct ManualTimerTests {
    private func hand(until: Double?) -> HandControl {
        let status = Samples.status(Samples.v2(["manual": ["active": true, "percent": 40, "until": until as Any? ?? NSNull()]]))
        return PanelModel.make(status: status, smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now).hand
    }

    @Test func `moving the slider keeps the time left on a running timer`() {
        let now = Samples.now
        let control = hand(until: now.timeIntervalSince1970 + 3492.2)
        #expect(control.timer(now: now) == .remaining(3493))
        #expect(control.timer(now: now).seconds == 3493)
        #expect(hand(until: now.timeIntervalSince1970 + 0.2).timer(now: now).seconds == 1)
        #expect(hand(until: now.timeIntervalSince1970 - 5).timer(now: now).seconds == 1)
    }

    @Test func `without a timer or without manual mode the chosen duration is sent`() {
        #expect(hand(until: nil).timer(now: Samples.now) == .choice(.untilSwitchBack))
        let off = PanelModel.make(status: Samples.status(Samples.v2()), smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(off.hand.timer(now: Samples.now) == .choice(.untilSwitchBack))
        #expect(DaemonClient.manual(percent: 55, timer: .remaining(3493)) == "manual 55 3493")
        #expect(DaemonClient.manual(percent: 55, timer: .choice(.hour)) == "manual 55 3600")
    }

    @Test func `the slider keeps its value until a status shows that manual value`() {
        let manual = hand(until: nil)
        #expect(manual.confirms(40) && !manual.confirms(60))
        // Fan speed changing in automatic never confirms a pending value.
        let off = PanelModel.make(status: Samples.status(Samples.v2()), smc: Samples.smc(manual: false, rpm: 2000), fallbackCurve: .standard, now: Samples.now)
        #expect(!off.hand.confirms(off.hand.percent))
        #expect(!off.hand.confirms(60))
    }
}

@MainActor
struct SeriesCacheTests {
    @Test func `the series is built once while only the pointer moves`() {
        let cache = SeriesCache<HistoryKey, Int>()
        let rings = RingData()
        let key = HistoryKey(range: .hour, rings: rings, memory: History(), curve: .standard)
        for _ in 0..<50 { _ = cache.value(for: HistoryKey(range: .hour, rings: rings, memory: History(), curve: .standard)) { 1 } }
        #expect(cache.builds == 1)
        #expect(cache.value(for: key) { 2 } == 1)
    }

    @Test func `a new range or a new read of the ring files builds it again`() {
        var rings = RingData()
        let cache = SeriesCache<HistoryKey, Int>()
        func read(_ range: HistoryRange) { _ = cache.value(for: HistoryKey(range: range, rings: rings, memory: History(), curve: .standard)) { 0 } }
        read(.hour)
        read(.hour)
        read(.day)
        #expect(cache.builds == 2)
        rings.temps5s = []
        read(.day)
        #expect(cache.builds == 3)
        rings.events = [EventRecord(time: 1, seq: 1, type: 0, arg: 0)]
        read(.day)
        #expect(cache.builds == 4)
        #expect(ProcessKey(range: .day, rings: rings) != ProcessKey(range: .day, rings: RingData()))
        #expect(ProcessKey(range: .day, rings: rings) == ProcessKey(range: .day, rings: rings))
    }

    @Test func `the app's own samples only count while they draw the ten minutes`() {
        var memory = History()
        let now = Samples.now
        memory.append(HistorySample(time: now, average: 80, reading: 81, fans: [4000], level: 3))
        let fresh = HistorySample(time: now.addingTimeInterval(1), average: 80, reading: 81, fans: [4000], level: 3)
        var later = memory
        later.append(fresh)
        func key(_ range: HistoryRange, _ memory: History, _ rings: RingData = RingData()) -> HistoryKey {
            HistoryKey(range: range, rings: rings, memory: memory, curve: .standard)
        }
        #expect(key(.tenMinutes, memory) != key(.tenMinutes, later))
        #expect(key(.hour, memory) == key(.hour, later))
        var rings = RingData()
        rings.temps5s = [TempRecord(time: 5, average: 80, low: 79, high: 81, fans: [], targetRpm: 0, level: 0, profile: 3, flags: 0)]
        #expect(key(.tenMinutes, memory, rings) == key(.tenMinutes, later, rings))
    }

    @Test func `the pointer finds the nearest record and the manual percent without scanning`() {
        let events = [
            EventRecord(time: 100, seq: 1, type: EventRecord.Kind.manualOn.rawValue, arg: 40),
            EventRecord(time: 150, seq: 2, type: EventRecord.Kind.profile.rawValue, arg: 3),
            EventRecord(time: 200, seq: 3, type: EventRecord.Kind.manualOn.rawValue, arg: 70),
        ]
        let percents = ManualPercents(events)
        #expect(percents.percent(at: 99) == nil)
        #expect(percents.percent(at: 100) == 40)
        #expect(percents.percent(at: 199.9) == 40)
        #expect(percents.percent(at: 5000) == 70)

        let now = Samples.now
        let temps = [10.0, 15, 20, 40, 45].map {
            TempRecord(time: now.timeIntervalSince1970 - 60 + $0, average: 80, low: 79, high: 81, fans: [4000, 4000], targetRpm: 4000, level: 3, profile: 3, flags: 0)
        }
        let series = HistorySeries.make(range: .tenMinutes, now: now, rings: RingData(temps5s: temps), calendar: Samples.utc)
        func fraction(_ seconds: Double) -> Double { (600 - 60 + seconds) / 600 }
        #expect(series.point(at: fraction(16))?.time == now.addingTimeInterval(-45))
        #expect(series.point(at: fraction(30))?.isGap == false)
        #expect(series.point(at: fraction(44))?.time == now.addingTimeInterval(-15))
        #expect(series.point(at: 0)?.time == now.addingTimeInterval(-50))
        #expect(series.point(at: 0.9999)?.time == now.addingTimeInterval(-15))
    }
}
