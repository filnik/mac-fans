import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FanMonitor

private func panel(_ changes: [String: Any] = [:], smc: SMCSample = Samples.smc(manual: false)) -> PanelModel {
    PanelModel.make(status: Samples.status(Samples.v2(changes)), smc: smc, fallbackCurve: .standard, now: Samples.now)
}

private var quiet: [String: Any] {
    ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "curve_level": 3, "target_rpm": 0]
}

struct OldServiceTests {
    @Test func `a fancurve without quiet or service needs updating and keeps the commands it knows`() {
        for missing in ["quiet", "service"] {
            var fields = Samples.v2()
            fields[missing] = nil
            let model = PanelModel.make(status: Samples.status(fields), smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
            #expect(model.link == .needsUpdate && model.settings.link == .needsUpdate, "without \(missing)")
            #expect(model.footer == "fancurve update pending" && !model.footerIsWarning)
            #expect(model.hand.enabled && !model.profile.disabled)
        }
        let current = panel()
        #expect(current.link == .ready && !current.footerIsWarning && current.footer.hasPrefix("fancurve running"))
        #expect(Samples.status(Samples.v2())?.v2?.service == StatusV2.Service(version: "0.1.0", build: 1))
        #expect(DaemonLink.needsUpdate.takesCommands && DaemonLink.ready.takesCommands && !DaemonLink.outdated.takesCommands)
        #expect(DaemonLink.needsUpdate.isOld && DaemonLink.outdated.isOld && !DaemonLink.ready.isOld && !DaemonLink.notRunning.isOld)
    }
}

struct EnergyModeCardTests {
    private func apple(_ profile: Profile, _ energy: [String: Any]) -> PanelModel {
        panel([
            "profile": profile.rawValue, "profile_ac": profile.rawValue, "curve": NSNull(), "reason": "apple", "level": 0,
            "curve_level": 0, "target_rpm": 0, "energy_mode": energy,
        ])
    }

    @Test func `the Apple profile card states the energy mode macOS reports and not the one asked for`() {
        #expect(apple(.apple, ["ac": 2, "battery": 0, "error": NSNull()]).card.detail.hasPrefix("High Power Mode is on."))
        #expect(apple(.apple, ["ac": 1, "battery": 0, "error": NSNull()]).card.detail.hasPrefix("Low Power Mode is on."))
        for energy in [["ac": 0, "battery": 1, "error": NSNull()], ["ac": -1, "battery": 1, "error": NSNull()], ["error": NSNull()]] {
            #expect(apple(.apple, energy).card.detail.hasPrefix("This profile leaves them to macOS."), "\(energy)")
        }
    }

    @Test func `the quiet card says Automatic only when macOS reports it`() {
        func detail(_ changes: [String: Any]) -> String { panel(quiet.merging(changes) { $1 }).card.detail }
        #expect(detail([:]) == "Fans with Apple until the call ends. Energy mode Automatic, or Low Power if the chip gets hot. Max cooling still applies.")
        #expect(detail(["energy_mode": ["ac": 2, "battery": 0, "error": NSNull()]])
            == "Fans with Apple until the call ends. High Power Mode stays on. Max cooling still applies.")
        #expect(detail(["power_source": "battery", "energy_mode": ["ac": 0, "battery": 1, "error": "pmset timed out"]])
            == "Fans with Apple until the call ends. Low Power Mode stays on. Max cooling still applies.")
        #expect(detail(["energy_mode": ["ac": -1, "battery": 0, "error": NSNull()]])
            == "Fans with Apple until the call ends. Max cooling still applies.")
    }

    @Test func `the quiet card says Low Power and since when once the chip got hot`() {
        func detail(_ changes: [String: Any]) -> String { panel(quiet.merging(changes) { $1 }).card.detail }
        let since = 1_764_680_000.0
        let time = Format.time(Date(timeIntervalSince1970: since), .current)
        let hot: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_100, "low_power_since": since],
                                  "energy_mode": ["ac": 1, "battery": 0, "error": NSNull()]]
        #expect(detail(hot) == "Fans with Apple until the call ends. Low Power since \(time): the chip got hot. Max cooling still applies.")
        // Without the key, or with null, the card does not claim it.
        let cold = ["quiet": ["active": true, "until": 1_764_680_100, "low_power_since": NSNull()]]
        #expect(!detail(cold).contains("Low Power since"))
        // macOS does not report Low Power on this source yet, or refused it: the applying or error text, never the claim.
        let applying = hot.merging(["energy_mode": ["ac": 0, "battery": 0, "error": NSNull()], "energy_mode_pending": ["ac": 1, "battery": NSNull()]]) { $1 }
        #expect(detail(applying) == "Fans with Apple until the call ends. Applying Low Power… Max cooling still applies.")
        let refused = hot.merging(["energy_mode": ["ac": 0, "battery": 0, "error": "powermode 1 not in effect on ac"]]) { $1 }
        #expect(detail(refused) == "Fans with Apple until the call ends. macOS did not apply the energy mode. Max cooling still applies.")
    }
}

struct QuietHandTests {
    @Test func `by hand stays off while the fans are quiet for a call whatever the card shows`() {
        let warming = panel(quiet.merging(["warming": true, "warm_readings": 2]) { $1 })
        #expect(warming.card.title == "Measuring after wake")
        #expect(!warming.hand.enabled && warming.hand.caption.isEmpty && warming.quiet.on)
        // Max cooling keeps its own reason.
        let hot = panel(quiet.merging(["reason": "emergency", "level": 6, "curve_level": 6, "target_rpm": -1]) { $1 })
        #expect(!hot.hand.enabled && hot.hand.caption.hasPrefix("Not available while the chip is at 105 °C or more."))
        #expect(panel(["warming": true, "warm_readings": 2]).hand.enabled)
    }
}

struct MenuBarChangeTests {
    private let before = MenuBarState(text: "72°", tone: .orange, warning: false, accessibilityLabel: "Chip 72°. Down to 3,200 rpm in 1:04")

    @Test func `a status item whose spoken label alone changed is not drawn again`() {
        var later = before
        later.accessibilityLabel = "Chip 72°. Down to 3,200 rpm in 1:03"
        #expect(MenuBarLabel.change(from: (before, false), to: later, dark: false) == .describe)
        #expect(MenuBarLabel.change(from: (before, false), to: before, dark: false) == .none)
    }

    @Test func `a status item that looks different is drawn again`() {
        #expect(MenuBarLabel.change(from: nil, to: before, dark: false) == .redraw)
        #expect(MenuBarLabel.change(from: (before, false), to: before, dark: true) == .redraw)
        var changes: [MenuBarState] = Array(repeating: before, count: 5)
        changes[0].text = "73°"
        changes[1].tone = .plain
        changes[2].warning = true
        changes[3].hand = true
        changes[4].badge = true
        for state in changes { #expect(MenuBarLabel.change(from: (before, false), to: state, dark: false) == .redraw) }
    }

    @Test func `a countdown in the card changes the label of the status item and nothing it draws`() {
        func model(_ downIn: Double) -> PanelModel { panel(["down_in": downIn, "down_to_rpm": 3200, "down_hold": 180]) }
        let first = model(64).menu, second = model(63).menu
        #expect(first.accessibilityLabel != second.accessibilityLabel)
        #expect(MenuBarLabel.change(from: (first, false), to: second, dark: false) == .describe)
    }
}

struct HistoryReviewTests {
    /// 2025-12-02 12:00:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_764_676_800)
    private var end: Double { now.timeIntervalSince1970 }

    @Test func `a sleep that macOS announced and never came is not a sleep in History`() {
        let events = [
            EventRecord(time: end - 3600, seq: 1, type: 6, arg: 0), EventRecord(time: end - 3540, seq: 2, type: 7, arg: 1),
            EventRecord(time: end - 1800, seq: 3, type: 6, arg: 0), EventRecord(time: end - 600, seq: 4, type: 7, arg: 0),
        ]
        let real = TimeSpan(from: now.addingTimeInterval(-1800), to: now.addingTimeInterval(-600))
        #expect(HistorySeries.sleepSpans(events, start: now.addingTimeInterval(-7200), end: now) == [real])
        let series = HistorySeries.make(range: .sixHours, now: now, rings: RingData(events: events), calendar: Samples.utc)
        #expect(series.sleeps == [real] && series.stats[3] == HistoryStat(label: "Asleep", value: "20 min", detail: "11:30–11:50"))
    }

    @Test func `the reader takes the highest level of the interval and the Power Nap flag`() {
        let data = RingBuilder.temps([RingBuilder.temp(100, level: 2, flags: 16, levelMax: 5), RingBuilder.temp(105, level: 3, flags: 3)])
        let records = RingFile.temps(data, magic: "FT5S")
        #expect(records.map(\.levelMax) == [5, 0] && records.map(\.peakLevel) == [5, 3])
        #expect(records.map(\.isPowerNap) == [true, false] && records.map(\.isManual) == [false, true])
    }

    @Test func `a point of History shows the highest level of its interval and says when it was Power Nap`() throws {
        let curve = try #require(Profile.moderate.curve)
        func record(_ secondsAgo: Double, level: Int, peak: Int, flags: UInt8 = 0, profile: Profile = .moderate) -> TempRecord {
            TempRecord(
                time: end - secondsAgo, average: 80, low: 79, high: 81, fans: [3000, 3000], targetRpm: 3200, level: level,
                profile: profile.index, flags: flags, levelMax: peak)
        }
        let raw = HistorySeries.make(
            range: .tenMinutes, now: now,
            rings: RingData(temps5s: [record(10, level: 2, peak: 4), record(5, level: 2, peak: 3, flags: 16, profile: .apple)]), calendar: Samples.utc)
        #expect(raw.points.map(\.controlLabel) == ["Curve", "Power Nap"])
        #expect(raw.points.map(\.control) == [Format.speed(curve.rpm[4]), Format.speed(curve.rpm[3])])
        let start = now.addingTimeInterval(-600)
        let dark = (0..<5).map { record(570 - Double($0) * 60, level: 1, peak: 1, flags: 16, profile: .apple) }
        let mixed = (0..<5).map { record(270 - Double($0) * 60, level: 1, peak: 1, flags: $0 == 0 ? 16 : 0) }
        let points = HistorySeries.buckets(dark + mixed, start: start, size: 300, count: 2)
        #expect(points.map(\.controlLabel) == ["Power Nap", "Control"] && points.map(\.control) == ["Apple", "Moderate"])
    }
}

struct CallDetectionTests {
    @Test func `the call detector goes by process as soon as Core Audio lists its clients and stays there`() {
        var detection = CallDetection()
        detection.update(listed: false)
        #expect(!detection.byProcess)
        detection.update(listed: true)
        #expect(detection.byProcess)
        detection.update(listed: false)
        #expect(detection.byProcess)
    }

    @Test func `a client whose bundle could not be read is asked again`() {
        #expect(CallDetection.client(bundle: nil) == .unknown)
        #expect(CallDetection.client(bundle: "net.whatsapp.WhatsApp") == .call("WhatsApp"))
        #expect(CallDetection.client(bundle: "com.apple.finder") == .other && CallDetection.client(bundle: "") == .other)
    }
}

@MainActor
struct OverviewLayoutTests {
    /// What PanelView leaves to a tab: 420 × 640 less the tab bar, the margins and the footer.
    private let room = CGSize(width: 388, height: 535)

    private func height(fans count: Int) -> Double {
        let fans = (0..<count).map { _ in FanReading(current: 2400, target: 2400, minimum: 1200, maximum: 5200, isManual: true) }
        let status = Samples.status(Samples.v2(["fans": Array(repeating: ["by_apple": false, "error": false], count: count)]))
        let model = PanelModel.make(
            status: status, smc: SMCSample(fans: fans, sensors: Samples.smc(manual: true).sensors), fallbackCurve: .standard, now: Samples.now)
        #expect(model.fans.count == count)
        let host = NSHostingController(rootView: OverviewView(model: model, t: .light, scrollsWhenTight: false).frame(width: room.width))
        return host.sizeThatFits(in: room).height
    }

    @Test func `quiet during a call fits the French panel`() throws {
        let status = Samples.status(Samples.v2(["reason": "quiet", "quiet": ["active": true, "until": 1_764_680_100]]))
        var model = PanelModel.make(status: status, smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        func french(_ key: String) throws -> String {
            try #require(LocalizationTests.entries.first { $0.key == key }?.texts["fr"]?.first)
        }
        model.card.title = try french(model.card.title)
        // The detail is made of sentences that are each in the catalog.
        model.card.detail = try [
            "Fans with Apple until the call ends.", "Energy mode Automatic, or Low Power if the chip gets hot.", "Max cooling still applies.",
        ].map(french).joined(separator: " ")
        model.card.button = try french(#require(model.card.button))
        // Quiet Fans, on under By hand, takes the line of its caption.
        #expect(model.hand.caption.isEmpty && model.quiet.on)
        let host = NSHostingController(rootView: OverviewView(model: model, t: .light, scrollsWhenTight: false).frame(width: room.width))
        #expect(host.sizeThatFits(in: room).height <= room.height)
    }

    @Test func `manual until you switch back fits the German panel with both fans and Quiet Fans`() throws {
        let status = Samples.status(Samples.v2([
            "keep_awake": ["enabled": true, "active": true], "manual": ["active": true, "percent": 45, "until": NSNull()], "level": 2, "curve_level": 2,
        ]))
        var model = PanelModel.make(status: status, smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now)
        let key = "%@ is paused until you switch back. Max cooling at %@ °C turns manual mode off."
        let german = try #require(LocalizationTests.entries.first { $0.key == key }?.texts["de"]?.first)
        model.card.detail = german.replacingOccurrences(of: "%1$@", with: "Moderat").replacingOccurrences(of: "%2$@", with: "105")
        #expect(model.fans.count == 2 && model.quiet.enabled)
        let host = NSHostingController(rootView: OverviewView(model: model, t: .light, scrollsWhenTight: false).frame(width: room.width))
        #expect(host.sizeThatFits(in: room).height <= room.height)
    }

    @Test func `Quiet Fans under By hand fits the tallest Overview in manual mode and in a quiet call`() {
        let awake = ["enabled": true, "active": true]
        let manual = Samples.status(Samples.v2([
            "keep_awake": awake, "manual": ["active": true, "percent": 60, "until": 1_764_683_492.0], "level": 2, "curve_level": 2,
        ]))
        let suspended = Samples.status(Samples.v2([
            "keep_awake": awake, "reason": "quiet", "quiet": ["active": true, "until": 1_764_680_100], "level": 0, "curve_level": 3,
            "target_rpm": 0, "manual": ["active": true, "percent": 60, "until": NSNull()],
        ]))
        for (status, phase) in [(manual, CallQuiet.Phase.idle), (suspended, .quiet), (suspended, .held)] {
            let model = PanelModel.make(
                status: status, smc: Samples.smc(manual: phase == .idle), fallbackCurve: .standard, now: Samples.now, quiet: phase)
            #expect(model.keepingAwake)
            let host = NSHostingController(rootView: OverviewView(model: model, t: .light, scrollsWhenTight: false).frame(width: room.width))
            #expect(host.sizeThatFits(in: room).height <= room.height, "\(phase)")
        }
    }

    @Test func `the Overview of a Mac with ten fans fits the panel`() {
        #expect(height(fans: 10) <= room.height)
        #expect(height(fans: 2) <= room.height)
    }
}

struct ReportPromiseTests {
    @Test func `the report dialog says what is removed and asks to read the rest`() {
        let promise = ReportSheet.promise
        #expect(!promise.contains("Personal data is left out"))
        for part in ["Nothing is sent until you choose", "home folder", "user and computer names", "serial numbers", "UUIDs", "before you send"] {
            #expect(promise.contains(part), "\(part) is missing in: \(promise)")
        }
        // What the filter cannot know to be private stays in: the reason the text makes no wider promise.
        let identity = ReportIdentity(user: "alice", fullName: "Alice Liddell", home: "/Users/alice", hosts: ["Alices-MacBook-Pro"])
        let typed = DiagnosticReport.scrub("On Wi-Fi Willow Guest, after /bin/zsh -l in /Users/alice/dev/acme-app", identity)
        #expect(typed == "On Wi-Fi Willow Guest, after /bin/zsh -l in ~/dev/acme-app")
    }
}
