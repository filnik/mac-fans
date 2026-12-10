import Foundation
import Testing
@testable import FanMonitor

struct MenuBarStateTests {
    private func menu(_ changes: [String: Any] = [:], hottest: Double? = 85) -> MenuBarState {
        MenuBarState.make(status: Samples.status(changes), hottest: hottest)
    }

    @Test func `orange while fancurve holds the fans`() {
        let state = menu()
        #expect(state.text == "84°")
        #expect(state.tone == .orange)
        #expect(!state.warning)
    }

    @Test func `orange while waiting to step down`() {
        #expect(menu(["average": 76.9, "down_in": 130, "down_to_rpm": 3200]).tone == .orange)
    }

    @Test func `plain below the first threshold`() {
        let state = menu(["average": 52.1, "level": 0, "curve_level": 0, "target_rpm": 0])
        #expect(state.text == "52°")
        #expect(state.tone == .plain)
    }

    @Test func `plain when Apple already spins the fans faster`() {
        #expect(menu(["average": 70.8, "level": 1, "target_rpm": 2500, "fans": Samples.byApple]).tone == .plain)
    }

    @Test func `red at max cooling`() {
        let state = menu(["average": 101.2, "level": 6, "target_rpm": -1, "reason": "emergency"])
        #expect(state.text == "101°")
        #expect(state.tone == .red)
    }

    @Test func `red without a number when the sensors stop answering`() {
        let state = menu(["average": NSNull(), "reading": NSNull(), "level": 6, "reason": "sensors", "failed_readings": 3])
        #expect(state.text == "—°")
        #expect(state.tone == .red)
    }

    @Test func `plain with the hottest sensor while measuring`() {
        let state = menu(["warming": true, "warm_readings": 3, "average": NSNull()], hottest: 58.2)
        #expect(state.text == "58°")
        #expect(state.tone == .plain)
        #expect(!state.warning)
    }

    @Test func `plain with a warning and the hottest sensor when fancurve is not running`() {
        let state = menu(["state": "stopped"], hottest: 84.1)
        #expect(state.text == "84°")
        #expect(state.tone == .plain)
        #expect(state.warning)
    }
}

struct PanelModelTests {
    private func model(_ changes: [String: Any] = [:], smc: SMCSample = Samples.smc(manual: true)) -> PanelModel {
        PanelModel.make(status: Samples.status(changes), smc: smc, fallbackCurve: .standard, now: Samples.now)
    }

    @Test func `fancurve holding the fans`() {
        let model = model()
        #expect(model.hero == ReadingLabel(value: "84.1", label: "Average, last 30 s", key: nil))
        #expect(model.side == ReadingLabel(value: "93.9", label: "Now on", key: "TVD0"))
        #expect(model.card.title == "fancurve holds the fans at 4,000 rpm")
        #expect(model.card.detail == "Band 82–88 °C. The fans slow down after 3 min below 78 °C.")
        #expect(model.ladder.labels == ["Apple", "2,500", "3,200", "4,000", "4,800", "Max"])
        #expect(model.ladder.level == 3)
        #expect(model.ladder.style == .orange)
        #expect(model.fans.map(\.control) == ["fancurve", "fancurve"])
        #expect(model.fans[0].detail == "curve 4,000")
        #expect(model.fans[1].maximum == "5,777")
        #expect(model.footer == "fancurve running, last reading 2 s ago")
        #expect(model.menu.accessibilityLabel == "Chip 84°. fancurve holds the fans at 4,000 rpm")
    }

    @Test func `the countdown keeps running between two writes of the file`() {
        let model = model(["average": 76.9, "down_in": 131.5, "down_to_rpm": 3200])
        #expect(model.card.icon == .timer)
        #expect(model.card.title == "Down to 3,200 rpm in 2:10")
        #expect(model.card.detail == "The average has been below 78 °C for 0:50. If it stays there, the fans slow down.")
    }

    @Test func `Apple is higher`() {
        let model = model(
            ["average": 70.8, "level": 1, "curve_level": 1, "target_rpm": 2500, "fans": Samples.byApple],
            smc: Samples.smc(manual: false, rpm: 2710))
        #expect(model.card.title == "Apple is spinning the fans faster")
        #expect(model.card.detail == "The curve asks for 2,500 rpm. fancurve never goes below Apple, so Apple keeps them.")
        #expect(model.ladder.style == .neutral)
        #expect(model.fans.map(\.control) == ["Apple", "Apple"])
        #expect(model.fans[0].detail == "higher than curve")
    }

    @Test func `cool with the fans stopped`() {
        let model = model(["average": 52.1, "level": 0, "curve_level": 0, "target_rpm": 0], smc: Samples.smc(manual: false, rpm: 0))
        #expect(model.card.title == "Apple controls the fans. They are stopped.")
        #expect(model.card.detail == "The curve takes over once the average stays at 68 °C or more for two readings in a row.")
        #expect(model.fans[0].detail == "automatic")
    }

    @Test func `max cooling never says emergency`() {
        let model = model(["average": 101.2, "reading": 105.8, "level": 6, "target_rpm": -1, "reason": "emergency"])
        #expect(model.card.tone == .red)
        #expect(model.card.title == "Max cooling: fans at full speed")
        #expect(model.card.detail == "The chip read 105 °C or more twice in a row. Full speed until it reads below 100 °C.")
        #expect(!(model.card.title + model.card.detail + model.hand.caption + model.menu.accessibilityLabel).lowercased().contains("emergency"))
        #expect(model.ladder.level == 5)
        #expect(model.ladder.style == .red)
        #expect(model.fans[0].detail == "maximum")
        #expect(model.fans[0].dot == .red)
    }

    @Test func `measuring after wake shows the hottest sensor and the readings taken`() {
        let model = model(
            ["warming": true, "warm_readings": 3, "average": NSNull(), "level": 0, "target_rpm": 0],
            smc: Samples.smc(manual: false, rpm: 1352, hottest: 58.2))
        #expect(model.hero == ReadingLabel(value: "58.2", label: "Hottest now on", key: "TVD0"))
        #expect(model.side == nil)
        #expect(model.card.title == "Measuring after wake")
        #expect(model.card.dots == 3)
        #expect(model.ladder.needle == nil)
        #expect(model.footer == "fancurve running, reading every second")
    }

    @Test func `not running shows what the curve would do`() {
        let model = PanelModel.make(status: Samples.status(["state": "stopped"]), smc: Samples.smc(manual: false, rpm: 1357, hottest: 84.1),
                                    fallbackCurve: .standard, now: Samples.now, handback: FanHandback.Reading(modes: [0, 0], ftst: 0))
        #expect(model.card.tone == .amber)
        #expect(model.card.title == "fancurve isn’t running")
        // (9 Dec 2026) on this Mac's fans, as fancurve runs the levels: 4,000 rpm is under the sample's 5,349 and its
        // 5,777 is the reference, so it stays 4,000 on both.
        #expect(model.card.detail == "Apple controls the fans. fancurve would run them at 4,000 rpm.")
        #expect(model.ladder.style == .would)
        #expect(model.ladder.level == 3)
        #expect(model.level == nil)
        #expect(model.footerIsWarning)
    }

    @Test func `a fan left in manual without fancurve is shown as manual`() {
        let model = model(["state": "stopped"], smc: Samples.smc(manual: true, rpm: 3000))
        #expect(model.fans[0].control == "Manual")
        #expect(model.fans[0].detail == "target 3,000")
    }

    @Test(arguments: [(52.1, 0.0), (84.1, 3.0), (101.2, 5.0)])
    func `the marker sits inside the band of its temperature`(temperature: Double, band: Double) {
        let position = Ladder.position(of: temperature, on: .standard) * 6
        #expect(position > band && position < band + 1)
    }
}

struct ProfileAndManualModelTests {
    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }

    private func model(_ changes: [String: Any] = [:], smc: SMCSample = Samples.smc(manual: true), ended: Date? = nil) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2(changes)), smc: smc, fallbackCurve: .standard, now: Samples.now, manualEnded: ended,
            calendar: Self.utc)
    }

    @Test func `the old daemon keeps today's panel and disables the new controls`() {
        let model = PanelModel.make(status: Samples.status(), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now)
        #expect(model.card.title == "fancurve holds the fans at 4,000 rpm")
        #expect(model.link == .outdated)
        #expect(model.profile.disabled)
        #expect(model.profile.selected == .moderate)
        #expect(!model.hand.enabled)
        #expect(model.hand.caption == "Needs a newer fancurve.")
        #expect(model.settings.link == .outdated)
    }

    @Test func `not running disables the controls with its reason`() {
        let model = PanelModel.make(status: nil, smc: Samples.smc(manual: false, rpm: 1357), fallbackCurve: .standard, now: Samples.now)
        #expect(model.link == .notRunning)
        #expect(model.hand.caption == "Needs fancurve running.")
        #expect(model.profile.disabled)
    }

    @Test func `a curve profile on the power adapter`() {
        let model = model()
        #expect(model.link == .ready)
        #expect(model.profile == ProfileRow(selected: .moderate, source: "Power adapter", other: "On battery: Apple"))
        #expect(model.hand.enabled && !model.hand.isManual)
        #expect(model.hand.percent == 63)
        #expect(model.hand.tone == .orange)
        #expect(model.hand.caption == "Drag to set both fans yourself. Moderate pauses until you switch back.")
        #expect(model.keepingAwake)
        let energy = [EnergyRow(source: .ac, mode: 0, choice: 0), EnergyRow(source: .battery, mode: 0, choice: 0)]
        #expect(model.settings == SettingsModel(ac: .moderate, battery: .apple, keepAwake: true, link: .ready, energy: energy))
    }

    @Test func `manual pauses Apple fan control`() {
        let apple: [String: Any] = ["profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0,
                                    "curve_level": 0, "target_rpm": 0]
        let model = model(apple)
        #expect(model.hand.caption
            == "Drag to set both fans yourself. Apple's fan control pauses until you switch back.")
        // (10 Dec 2026, review) "both" only for two fans, as the manual card's title
        let one: [String: Any] = ["fans": [["by_apple": false, "error": false]]]
        let three: [String: Any] = ["fans": Array(repeating: ["by_apple": false, "error": false] as [String: Any], count: 3)]
        #expect(self.model(apple.merging(one) { $1 }).hand.caption
            == "Drag to set the fan yourself. Apple's fan control pauses until you switch back.")
        #expect(self.model(one).hand.caption == "Drag to set the fan yourself. Moderate pauses until you switch back.")
        #expect(self.model(three).hand.caption == "Drag to set the fans yourself. Moderate pauses until you switch back.")
        #expect(self.model(apple.merging(three) { $1 }).hand.caption
            == "Drag to set the fans yourself. Apple's fan control pauses until you switch back.")
        // Counted as the manual card's title counts them: a fan whose limits look wrong isn't one manual mode drives
        let oneWrong: [String: Any] = ["fans": [["by_apple": false, "error": false], ["by_apple": false, "error": true, "no_limits": true]]]
        #expect(self.model(oneWrong).hand.caption == "Drag to set the fan yourself. Moderate pauses until you switch back.")
        // (review 5) no_limits comes with error false where fancurve isn't asked to drive the fans (the Apple profile,
        // level 0, quiet): the flag alone counts. The 16" M1 Pro with fan 2's limits wrong; with none left, the reason
        let m1Pro: [String: Any] = ["fans": [["by_apple": true, "error": false], ["by_apple": true, "error": false, "no_limits": true]]]
        #expect(self.model(apple.merging(m1Pro) { $1 }).hand.caption
            == "Drag to set the fan yourself. Apple's fan control pauses until you switch back.")
        let allWrong: [String: Any] = ["fans": Array(repeating: ["by_apple": true, "error": false, "no_limits": true] as [String: Any], count: 2)]
        #expect(self.model(apple.merging(allWrong) { $1 }).hand.caption == "The fans’ limits look wrong, so fancurve leaves them to Apple.")
        // (review 6) A 14" M4 Pro with Ftst and fan 2's limits wrong: fancurve drives neither (fans_by limits), so manual
        // mode would drive none; three fans with one wrong leave two, never "both"
        let m4: [String: Any] = ["fans_by": "limits", "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true, "no_limits": true]]]
        #expect(self.model(m4).hand.caption == "Fan 2’s limits look wrong, so fancurve leaves the fans to Apple.")
        let threeOneWrong: [String: Any] = ["fans": [["by_apple": false, "error": false], ["by_apple": false, "error": false],
                                                     ["by_apple": false, "error": true, "no_limits": true]]]
        #expect(self.model(threeOneWrong).hand.caption == "Drag to set the fans yourself. Moderate pauses until you switch back.")
    }

    @Test func `aggressive averages over 15 s and shows its own curve`() {
        let curve: [String: Any] = [
            "thresholds": [62, 68, 74, 80, 86], "rpm": [0, 2800, 3500, 4300, 5000, -1], "hysteresis": 4, "hold": 180,
            "emergency_on": 105, "emergency_off": 100,
        ]
        let model = model(["profile": "aggressive", "profile_ac": "aggressive", "curve": curve, "level": 4, "target_rpm": 5000])
        #expect(model.hero.label == "Average, last 15 s")
        #expect(model.ladder.labels == ["Apple", "2,800", "3,500", "4,300", "5,000", "Max"])
        #expect(model.card.title == "fancurve holds the fans at 5,000 rpm")
        #expect(model.card.detail == "Band 80–86 °C. The fans slow down after 3 min below 76 °C.")
    }

    @Test func `the shorter wait after a big drop is explained when the daemon has it`() {
        let curve: [String: Any] = [
            "thresholds": [68, 75, 82, 88, 94], "rpm": [0, 2500, 3200, 4000, 4800, -1], "hysteresis": 4, "hold": 180, "hold_far": 60,
            "emergency_on": 105, "emergency_off": 100,
        ]
        #expect(model(["curve": curve]).card.detail == "Band 82–88 °C. The fans slow down after 3 min below 78 °C, or 1 min after a big drop.")
        #expect(model().card.detail == "Band 82–88 °C. The fans slow down after 3 min below 78 °C.")
    }

    @Test func `after a big drop the countdown counts from the shorter hold`() {
        let model = model(["average": 60, "down_in": 40.5, "down_to_rpm": 0, "down_hold": 60])
        #expect(model.card.title == "Back to Apple in 0:39")
        #expect(model.card.detail == "The average has been below 78 °C for 0:21. If it stays there, the fans slow down.")
    }

    @Test func `max cooling under an Apple profile still locks the slider`() {
        let model = model(["profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "emergency", "level": 6, "target_rpm": -1])
        #expect(model.card.title == "Max cooling: fans at full speed")
        #expect(!model.hand.enabled)
        #expect(model.menu.tone == .red)
    }

    @Test func `the Apple profile leaves the fans to macOS and says what Moderate would do`() {
        let model = model(
            ["profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0, "curve_level": 0, "target_rpm": 0],
            smc: Samples.smc(manual: false, rpm: 1357))
        #expect(model.card.tone == .neutral)
        #expect(model.card.title == "Apple controls the fans.")
        // (9 Dec 2026) each fan's level on its own limits (5,349 and 5,777 in the sample): both reach 4,000 rpm
        #expect(model.card.detail == "This profile leaves them to macOS. Moderate would run them at 4,000 rpm.")
        #expect(model.profile.text == Profile.apple.body)
        #expect(model.menu.tone == .plain)
        #expect(model.level == nil)
        #expect(model.fans.map(\.control) == ["Apple", "Apple"])
    }

    @Test func `a Mac without fans says so and shows no fan rows`() {
        let model = model(
            ["fans": [], "curve": NSNull(), "reason": "apple", "level": 0, "curve_level": 0, "target_rpm": 0],
            smc: SMCSample(sensors: [SensorReading(key: "TCMb", value: 85)]))
        #expect(model.card.title == "This Mac has no fans")
        #expect(model.card.detail == "fancurve records temperatures and processes.")
        #expect(model.fans.isEmpty)
        #expect(model.level == nil)
    }

    @Test func `on battery the card names the profile that comes back`() {
        let model = model(
            ["power_source": "battery", "profile": "apple", "curve": NSNull(), "level": 0, "target_rpm": 0, "average": 63.2],
            smc: Samples.smc(manual: false, rpm: 0))
        #expect(model.profile.source == "Battery")
        #expect(model.profile.other == "On power adapter: Moderate")
        #expect(model.card.title == "Apple controls the fans. They are stopped.")
        #expect(model.card.detail == "On battery the profile is Apple. Moderate comes back when you plug in.")
        #expect(model.profile.text == "macOS runs the fans as it would without fancurve. On power adapter the profile is Moderate.")
    }

    @Test func `manual mode is blue with a hand and a way back`() {
        let until = Samples.now.timeIntervalSince1970 + 3492
        let model = model(
            ["manual": ["active": true, "percent": 60, "until": until], "average": 79.8, "level": 2, "curve_level": 2, "reason": "manual",
             "target_rpm": 3749],
            smc: Samples.smc(manual: true, rpm: 3749))
        #expect(model.menu.tone == .blue && model.menu.hand)
        #expect(model.card.tone == .blue && model.card.icon == .hand)
        #expect(model.card.title == "Manual: both fans at 60%")
        #expect(model.card.detail == "Moderate comes back in 58:12. Max cooling at 105 °C turns manual mode off.")
        #expect(model.card.button == "Back to Moderate")
        #expect(model.profile.paused)
        #expect(model.ladder.style == .would && model.ladder.level == 2)
        #expect(model.hand.isManual && model.hand.percent == 60 && model.hand.tone == .blue)
        #expect(model.hand.duration == .hour)
        #expect(model.hand.until == "Back at 13:51")
        #expect(model.fans.map(\.control) == ["Manual", "Manual"])
        #expect(model.fans[0].detail == "target 3,749")
        #expect(model.fans[0].dot == .blue)
    }

    @Test func `a fan far below its new target is spinning up`() {
        let fans = [FanReading(current: 0, target: 5349, minimum: 1350, maximum: 5349, isManual: true),
                    FanReading(current: 5600, target: 5777, minimum: 1350, maximum: 5777, isManual: true)]
        let model = model(
            ["manual": ["active": true, "percent": 100, "until": NSNull()]],
            smc: SMCSample(fans: fans, sensors: Samples.smc(manual: true).sensors))
        #expect(model.fans.map(\.detail) == ["spinning up…", "target 5,777"])
        #expect(!PanelModel.spinningUp(FanReading(current: 0, target: 0, minimum: 1350, maximum: 5349, isManual: false)))
    }

    @Test func `manual without a timer is paused until switched back`() {
        let model = model(["manual": ["active": true, "percent": 45, "until": NSNull()]])
        #expect(model.card.detail == "Moderate is paused until you switch back. Max cooling at 105 °C turns manual mode off.")
        #expect(model.hand.duration == .untilSwitchBack)
        #expect(model.hand.until.isEmpty)
    }

    @Test func `max cooling that ended manual mode says so and locks the slider`() {
        let event: [String: Any] = ["seq": 4, "type": "manual_off_max_cooling", "time": Samples.now.timeIntervalSince1970 - 60]
        let model = model(["average": 103.9, "level": 6, "target_rpm": -1, "reason": "emergency", "event": event])
        #expect(model.card.detail == "The chip read 105 °C or more twice in a row, so manual mode is off. Full speed until it reads below 100 °C, then Moderate.")
        #expect(!model.hand.enabled)
        #expect(model.hand.caption == "Turned off at 12:52 by max cooling. You can take over again once the chip reads below 100 °C.")
        #expect(model.menu.tone == .red && !model.menu.hand)
    }

    @Test func `max cooling without manual mode only locks the slider`() {
        let model = model(["average": 101.2, "level": 6, "target_rpm": -1, "reason": "emergency"])
        #expect(model.hand.caption == "Not available while the chip is at 105 °C or more. Back once it reads below 100 °C.")
    }

    // (10 Dec 2026) Who has the fans is what fancurve says it decided (`fans_by`, PROTOCOL.md: Status file), never worked
    // out from the errors and the SMC's modes: the app cannot know whether the Mac has Ftst, a raw mode 3 from a 0, or a
    // read that failed. The status keeps the profile's reason, level and target meanwhile. The menu bar agrees with the
    // panel in every case.
    private let wrongLimits: [[String: Any]] = [["by_apple": false, "error": true], ["by_apple": false, "error": true, "no_limits": true]]
    private let errors: [[String: Any]] = [["by_apple": false, "error": true], ["by_apple": false, "error": true]]
    private let maxCooling: [String: Any] = ["average": 101.2, "level": 6, "target_rpm": -1, "reason": "emergency"]
    private let sensors: [String: Any] = ["average": NSNull(), "reading": NSNull(), "level": 6, "reason": "sensors", "failed_readings": 3]
    private let sixtyPercent: [String: Any] = [
        "manual": ["active": true, "percent": 60, "until": NSNull()], "average": 79.8, "level": 2, "curve_level": 2, "reason": "manual",
        "target_rpm": 3749,
    ]
    private var limits: [String: Any] { ["fans_by": "limits", "fans": wrongLimits] }
    private func macos(until: Double? = nil) -> [String: Any] {
        ["fans_by": "macos", "fans": errors, "fans_by_until": until.map { $0 as Any } ?? NSNull()]
    }

    /// The menu bar as `MenuBarState.make` gives it on its own, from the same status as the panel, with the spoken label
    /// the panel adds.
    private func menu(_ changes: [String: Any], smc: SMCSample, label: String) -> MenuBarState {
        var menu = MenuBarState.make(status: Samples.status(Samples.v2(changes)), hottest: smc.hottest?.value)
        menu.accessibilityLabel = label
        return menu
    }
    private func agrees(_ model: PanelModel, _ changes: [String: Any], smc: SMCSample) -> Bool {
        model.menu == menu(changes, smc: smc, label: model.menu.accessibilityLabel)
    }

    @Test func `with Ftst a fan whose limits look wrong keeps every fan with Apple, and the card says so`() {
        let smc = Samples.smc(manual: false, rpm: 2410)
        let model = model(limits, smc: smc)
        #expect(model.card.tone == .amber && model.card.icon == .alert)
        #expect(model.card.title == "The fans stay with Apple")
        #expect(model.card.detail == "Fan 2’s limits look wrong, so fancurve leaves the fans to Apple.")
        #expect(model.card.report && model.card.button == nil)
        // The level the profile asks for, dashed: never tinted as held, nor highlighted in History.
        #expect(model.ladder.level == 3 && model.ladder.style == .would)
        #expect(model.level == nil)
        // Fan 1 wrote nothing that failed: it is Apple's, as any fan Apple drives; fan 2 says why.
        #expect(model.fans.map(\.control) == ["Apple", "Apple"])
        #expect(model.fans.map(\.detail) == ["automatic", "limits look wrong"])
        #expect(model.menu.tone == .plain && !model.menu.hand && agrees(model, limits, smc: smc))
        #expect(model.menu.accessibilityLabel == "Chip 84°. The fans stay with Apple")
    }

    @Test func `when macOS keeps the fans the card says until when, if the status says`() {
        let smc = Samples.smc(manual: false, rpm: 2410)
        let until = macos(until: Samples.now.timeIntervalSince1970 + 480)
        let model = model(until, smc: smc)
        #expect(model.card.tone == .amber && model.card.title == "The fans stay with Apple")
        #expect(model.card.detail == "macOS is driving the fans: fancurve tries again at 13:01.")
        #expect(model.ladder.style == .would && model.ladder.level == 3 && model.level == nil)
        #expect(model.fans.map(\.detail) == ["automatic", "automatic"])
        #expect(model.menu.tone == .plain && agrees(model, until, smc: smc))
        // No time, or one already gone (a command ended the pause): no time in the sentence either
        for changes in [macos(), macos(until: Samples.now.timeIntervalSince1970 - 5)] {
            #expect(self.model(changes, smc: smc).card.detail == "macOS is driving the fans: fancurve can’t take them right now.")
        }
    }

    @Test func `without the field the panel and the menu bar go by the errors as before, never guessing who has the fans`() {
        // An older fancurve, or a word this app does not know: every fan in error and none in manual in the SMC is not
        // "the fans stay with Apple" any more; it is what the cards said before the field.
        for changes: [String: Any] in [["fans": errors], ["fans": errors, "fans_by": "someone"]] {
            let smc = Samples.smc(manual: false, rpm: 2410)
            let model = model(changes, smc: smc)
            #expect(model.card.tone == .orange && model.card.title == "fancurve holds the fans at 4,000 rpm")
            #expect(model.ladder.style == .orange && model.level == 3)
            #expect(model.fans.map(\.detail) == ["write failed", "write failed"])
            #expect(model.menu.tone == .orange && agrees(model, changes, smc: smc))
            let hot = maxCooling.merging(changes) { $1 }
            let max = self.model(hot, smc: smc)
            #expect(max.card.title == "Max cooling: fan write failed" && max.level == 5 && max.ladder.style == .red)
            #expect(max.menu.tone == .red && agrees(max, hot, smc: smc))
        }
    }

    @Test func `on the way down too the card does not say fancurve holds the fans`() {
        let changes = macos().merging(["average": 76.9, "down_in": 130, "down_to_rpm": 3200]) { $1 }
        let model = model(changes, smc: Samples.smc(manual: false, rpm: 2410))
        #expect(model.card.tone == .amber && model.card.title == "The fans stay with Apple")
        #expect(model.ladder.style == .would && model.ladder.path == nil && model.level == nil)
        #expect(model.menu.tone == .plain)
    }

    @Test func `every fan without plausible limits`() {
        let both = [["by_apple": false, "error": true, "no_limits": true], ["by_apple": false, "error": true, "no_limits": true]]
        let all = model(["fans_by": "limits", "fans": both], smc: Samples.smc(manual: false))
        #expect(all.card.detail == "The fans’ limits look wrong, so fancurve leaves them to Apple.")
        #expect(all.fans.map(\.detail) == ["limits look wrong", "limits look wrong"])
        let one: [String: Any] = ["fans_by": "limits", "fans": [["by_apple": false, "error": true, "no_limits": true]]]
        let single = SMCSample(fans: [FanReading(current: 2000, target: 0, minimum: 1200, maximum: 65535, isManual: false)], sensors: [])
        #expect(model(one, smc: single).card.detail == "Fan 1’s limits look wrong, so fancurve leaves it to Apple.")
        let three: [String: Any] = ["fans_by": "limits", "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true, "no_limits": true],
                                                                 ["by_apple": false, "error": true, "no_limits": true]]]
        let threeFans = SMCSample(fans: Array(repeating: FanReading(current: 2000, target: 0, minimum: 1200, maximum: 5777, isManual: false), count: 3),
                                  sensors: Samples.smc(manual: false).sensors)
        #expect(model(three, smc: threeFans).card.detail == "Some fans’ limits look wrong, so fancurve leaves the fans to Apple.")
    }

    // Without Ftst the daemon leaves only that fan to Apple and drives the others: no `fans_by`, and its `no_limits` says why.
    private let oneWrong: [[String: Any]] = [["by_apple": false, "error": false], ["by_apple": false, "error": true, "no_limits": true]]
    private var noFtst: SMCSample {
        SMCSample(fans: [FanReading(current: 4012, target: 4000, minimum: 1350, maximum: 5777, isManual: true),
                         FanReading(current: 2480, target: 0, minimum: 1350, maximum: 65535, isManual: false)],
                  sensors: Samples.smc(manual: true).sensors)
    }

    @Test func `without Ftst only the fan whose limits look wrong stays with Apple, and the card says which`() {
        let changes: [String: Any] = ["fans": oneWrong]
        let model = model(changes, smc: noFtst)
        #expect(model.card.title == "fancurve holds the fans at 4,000 rpm")
        #expect(model.card.detail == "Band 82–88 °C. The fans slow down after 3 min below 78 °C. Fan 2’s limits look wrong, so it stays with Apple.")
        #expect(model.ladder.style == .orange && model.level == 3)
        #expect(model.fans.map(\.detail) == ["curve 4,000", "limits look wrong"])
        #expect(model.menu.tone == .orange && agrees(model, changes, smc: noFtst))
    }

    @Test func `without Ftst a fan whose limits look wrong is no failed write, the healthy fan keeps its own state`() {
        // Max cooling: the healthy fan at its maximum, the other one left to Apple. Not "fan write failed".
        let hot = maxCooling.merging(["fans": oneWrong]) { $1 }
        let max = model(hot, smc: noFtst)
        #expect(max.card.title == "Max cooling: fans at full speed")
        #expect(max.card.detail.hasSuffix("Full speed until it reads below 100 °C. Fan 2’s limits look wrong, so it stays with Apple."))
        #expect(max.fans.map(\.detail) == ["maximum", "limits look wrong"] && max.level == 5)
        let quiet = sensors.merging(["fans": oneWrong]) { $1 }
        #expect(model(quiet, smc: noFtst).card.title == "Sensors not answering: fans at maximum")
        // The healthy fan's write did fail: that one says so, in its row and in the title.
        let both: [[String: Any]] = [["by_apple": false, "error": true], ["by_apple": false, "error": true, "no_limits": true]]
        let failed = model(maxCooling.merging(["fans": both]) { $1 }, smc: noFtst)
        #expect(failed.card.title == "Max cooling: fan write failed")
        #expect(failed.fans.map(\.detail) == ["write failed", "limits look wrong"])
        #expect(model(sensors.merging(["fans": both]) { $1 }, smc: noFtst).card.title == "Sensors not answering: fan write failed")
    }

    @Test func `without Ftst the manual card names the one fan it drives and the one with Apple`() {
        let smc = SMCSample(fans: [FanReading(current: 3749, target: 3749, minimum: 1350, maximum: 5777, isManual: true),
                                   FanReading(current: 2480, target: 0, minimum: 1350, maximum: 65535, isManual: false)],
                            sensors: Samples.smc(manual: true).sensors)
        let changes = sixtyPercent.merging(["fans": oneWrong]) { $1 }
        let model = model(changes, smc: smc)
        #expect(model.card.tone == .blue && model.card.title == "Manual: fan 1 at 60%")
        #expect(model.card.detail == "Moderate is paused until you switch back. Max cooling at 105 °C turns manual mode off. "
            + "Fan 2’s limits look wrong, so it stays with Apple.")
        #expect(model.fans.map(\.control) == ["Manual", "Apple"])
        #expect(model.fans.map(\.detail) == ["target 3,749", "limits look wrong"])
        #expect(model.menu.tone == .blue && model.menu.hand && agrees(model, changes, smc: smc))
        // Three fans, one with Apple: "fans", not "both"; every fan driven: "both", as before.
        let three = sixtyPercent.merging(["fans": oneWrong + [["by_apple": false, "error": false]]]) { $1 }
        let threeFans = SMCSample(fans: Array(repeating: FanReading(current: 3749, target: 3749, minimum: 1350, maximum: 5777, isManual: true), count: 3),
                                  sensors: smc.sensors)
        #expect(self.model(three, smc: threeFans).card.title == "Manual: fans at 60%")
        #expect(self.model(sixtyPercent, smc: Samples.smc(manual: true, rpm: 3749)).card.title == "Manual: both fans at 60%")
        // (10 Dec 2026, review) "both" only for two fans: one fan is named, three driven, or none, are "fans"
        let one = sixtyPercent.merging(["fans": [["by_apple": false, "error": false]]]) { $1 }
        #expect(self.model(one, smc: SMCSample(fans: [threeFans.fans[0]], sensors: smc.sensors)).card.title == "Manual: fan 1 at 60%")
        let all = sixtyPercent.merging(["fans": Array(repeating: ["by_apple": false, "error": false] as [String: Any], count: 3)]) { $1 }
        #expect(self.model(all, smc: threeFans).card.title == "Manual: fans at 60%")
        #expect(self.model(sixtyPercent.merging(["fans": [] as [Any]]) { $1 }, smc: smc).card.title == "Manual: fans at 60%")
    }

    @Test func `max cooling with every fan left to Apple: no full speed, no failed write, no level in History`() {
        let smc = Samples.smc(manual: false, rpm: 3100)
        let changes = maxCooling.merging(limits) { $1 }
        let model = model(changes, smc: smc)
        #expect(model.card.tone == .red && model.card.title == "Max cooling: the fans stay with Apple")
        #expect(model.card.detail == "The chip read 105 °C or more twice in a row. Fan 2’s limits look wrong, so fancurve leaves the fans to Apple.")
        // The bar's Max level, dashed.
        #expect(model.ladder.style == .would && model.ladder.level == 5)
        #expect(model.level == nil)
        #expect(model.menu.tone == .red && agrees(model, changes, smc: smc))
        // Max cooling that turned manual mode off says so, and still nothing about full speed.
        let event: [String: Any] = ["seq": 4, "type": "manual_off_max_cooling", "time": Samples.now.timeIntervalSince1970 - 60]
        #expect(self.model(changes.merging(macos()) { $1 }.merging(["event": event]) { $1 }, smc: smc).card.detail
            == "The chip read 105 °C or more twice in a row, so manual mode is off. macOS is driving the fans: fancurve can’t take them right now.")
    }

    @Test func `sensors not answering with every fan left to Apple keeps the count of failed readings`() {
        let smc = Samples.smc(manual: false, rpm: 2410)
        let changes = sensors.merging(macos()) { $1 }
        let model = model(changes, smc: smc)
        #expect(model.card.tone == .red && model.card.title == "Sensors not answering: the fans stay with Apple")
        #expect(model.card.detail == "3 readings in a row failed. macOS is driving the fans: fancurve can’t take them right now.")
        #expect(model.level == nil && model.ladder.style == .would)
        #expect(model.menu.tone == .red && agrees(model, changes, smc: smc))
    }

    @Test func `manual mode with every fan left to Apple: the card says so and that manual mode still holds`() {
        let smc = Samples.smc(manual: false, rpm: 2410)
        let changes = sixtyPercent.merging(limits) { $1 }
        let model = model(changes, smc: smc)
        #expect(model.card.tone == .amber && model.card.icon == .alert && model.card.title == "The fans stay with Apple")
        #expect(model.card.detail == "Fan 2’s limits look wrong, so fancurve leaves the fans to Apple. Manual resumes when fancurve can.")
        #expect(model.card.button == "Back to Moderate")
        #expect(model.hand.isManual && model.hand.percent == 60 && model.profile.paused)
        #expect(model.level == nil && model.ladder.style == .would)
        #expect(model.fans.map(\.detail) == ["automatic", "limits look wrong"])
        #expect(model.menu.tone == .plain && !model.menu.hand && agrees(model, changes, smc: smc))
    }

    @Test func `a line built before the Apple card is kept, the reason added before it`() {
        // Power Nap suspends manual mode: the line that says when it resumes stays, after the reason.
        let dark: [String: Any] = ["dark": true, "profile": "apple", "profile_ac": "apple", "manual": ["active": true, "percent": 60, "until": NSNull()]]
        let model = model(dark.merging(limits) { $1 }, smc: Samples.smc(manual: false, rpm: 2410))
        #expect(model.card.title == "The fans stay with Apple")
        #expect(model.card.detail == "Fan 2’s limits look wrong, so fancurve leaves the fans to Apple. Manual resumes when the Mac wakes up fully.")
        // Without Ftst the fan left to Apple comes before the line about manual mode.
        #expect(self.model(dark.merging(["fans": oneWrong]) { $1 }).card.detail
            .hasSuffix("Fan 2’s limits look wrong, so it stays with Apple. Manual resumes when the Mac wakes up fully."))
    }

    // Ftst that cannot be cleared: every fan held in manual at its maximum (`max_held`), whatever the profile, manual mode
    // or a call ask; a fan that cannot be held there is driven by nobody (`nobody`, `by_nobody`): a cooling failure.
    private let stuck: [String: Any] = ["fans_by": "max_held", "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true]]]
    private let nobody: [String: Any] = ["fans_by": "nobody", "fans": [["by_apple": false, "error": true], ["by_apple": false, "error": true, "by_nobody": true]]]
    private var atMaximum: SMCSample { Samples.smc(manual: true, rpm: 5777) }

    @Test func `fans held at maximum say so, not the curve's speed`() {
        let model = model(stuck, smc: atMaximum)
        #expect(model.card.tone == .red && model.card.icon == .alert && model.card.title == "Fans held at maximum")
        #expect(model.card.detail == "macOS can’t take the fans back, so fancurve keeps them at full speed until it can. Restart the Mac if this lasts.")
        #expect(model.ladder.style == .red && model.ladder.level == 5 && model.ladder.path == nil && model.level == 5)
        #expect(model.fans.map(\.control) == ["fancurve", "fancurve"] && model.fans.map(\.detail) == ["maximum", "maximum"])
        #expect(model.fans.map(\.dot) == [.red, .red])
        #expect(model.menu.tone == .red && agrees(model, stuck, smc: atMaximum))
        // In manual mode, with a call and with the Apple profile too: none of them is what the fans do.
        let manual = self.model(sixtyPercent.merging(stuck) { $1 }, smc: atMaximum)
        #expect(manual.card.title == "Fans held at maximum" && manual.card.button == "Back to Moderate")
        #expect(manual.card.detail.hasSuffix("Restart the Mac if this lasts. Manual resumes when fancurve can."))
        #expect(manual.hand.isManual && manual.hand.percent == 60 && !manual.menu.hand && manual.menu.tone == .red)
        let call: [String: Any] = ["quiet": ["active": true, "until": Samples.now.timeIntervalSince1970 + 300], "reason": "quiet", "level": 0]
        let quiet = self.model(call.merging(stuck) { $1 }, smc: atMaximum)
        // (10 Dec 2026, review) no End Now: on this card it read as ending the hold. Quiet Fans, on, ends the quiet.
        #expect(quiet.card.title == "Fans held at maximum" && quiet.card.button == nil && quiet.card.action == .backToProfile)
        #expect(quiet.quiet.on && quiet.quiet.enabled)
        let nobodyQuiet = self.model(call.merging(nobody) { $1 }, smc: atMaximum)
        #expect(nobodyQuiet.card.title == "No one is driving the fans" && nobodyQuiet.card.button == nil)
        // (10 Dec 2026, review) manual mode waiting for a call or a DarkWake waits for fancurve: the fans stay held after
        let waiting: [String: Any] = ["manual": ["active": true, "percent": 60, "until": NSNull()]]
        let suspended = self.model(call.merging(waiting) { $1 }.merging(stuck) { $1 }, smc: atMaximum)
        #expect(suspended.card.detail.hasSuffix("Restart the Mac if this lasts. Manual resumes when fancurve can."))
        let dark = self.model(["dark": true].merging(waiting) { $1 }.merging(nobody) { $1 }, smc: atMaximum)
        #expect(dark.card.title == "No one is driving the fans" && dark.card.detail.hasSuffix("Manual resumes when fancurve can."))
        let apple: [String: Any] = ["profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0, "target_rpm": 0]
        #expect(self.model(apple.merging(stuck) { $1 }, smc: atMaximum).card.title == "Fans held at maximum")
        // Max cooling keeps its title, true here, and adds why they stay at full speed afterwards.
        let hot = self.model(maxCooling.merging(stuck) { $1 }, smc: atMaximum)
        #expect(hot.card.title == "Max cooling: fans at full speed" && hot.level == 5)
        // (10 Dec 2026, review) held, they stay at full speed once it cools: never "until it reads below"
        #expect(hot.card.detail == "The chip read 105 °C or more twice in a row. macOS can’t take the fans back, so fancurve keeps them at full speed until it can.")
        let blind = self.model(sensors.merging(stuck) { $1 }, smc: atMaximum)
        #expect(blind.card.title == "Sensors not answering: fans at maximum")
        #expect(blind.card.detail == "3 readings in a row failed. macOS can’t take the fans back, so fancurve keeps them at full speed until it can.")
        // Manual mode turned off by it: never "then Moderate" either
        let event: [String: Any] = ["seq": 4, "type": "manual_off_max_cooling", "time": Samples.now.timeIntervalSince1970 - 60]
        let ended = self.model(maxCooling.merging(stuck) { $1 }.merging(["event": event]) { $1 }, smc: atMaximum)
        #expect(ended.card.detail == "The chip read 105 °C or more twice in a row, so manual mode is off. "
            + "macOS can’t take the fans back, so fancurve keeps them at full speed until it can.")
        #expect(self.model(maxCooling.merging(["event": event]) { $1 }, smc: atMaximum).card.detail.hasSuffix("then Moderate."))
    }

    @Test func `a fan nobody drives is a cooling failure, named, never the fans being with Apple`() {
        let smc = SMCSample(fans: [FanReading(current: 5777, target: 5777, minimum: 1350, maximum: 5349, isManual: true),
                                   FanReading(current: 1800, target: 0, minimum: 1350, maximum: 5777, isManual: false)],
                            sensors: Samples.smc(manual: true).sensors)
        let model = model(nobody, smc: smc)
        #expect(model.card.tone == .red && model.card.icon == .alert && model.card.title == "No one is driving the fans")
        #expect(model.card.detail == "Fan 2 isn’t held at its maximum, and macOS can’t take it back. Restart the Mac if this lasts.")
        #expect(model.ladder.style == .would && model.level == nil)
        #expect(model.fans.map(\.control) == ["fancurve", "No one"] && model.fans.map(\.detail) == ["maximum", "not at maximum"])
        #expect(model.fans.map(\.dot) == [.red, .red])
        #expect(model.menu.tone == .red && agrees(model, nobody, smc: smc))
        #expect(model.menu.accessibilityLabel == "Chip 84°. No one is driving the fans")
    }

    @Test func `at max cooling with every fan refusing its maximum the titles say no one drives them`() {
        // The case the guess got wrong: Ftst stuck at 1, every fan refusing its maximum at 105 °C, none in manual in the
        // SMC. It used to read as "the fans stay with Apple"; fancurve now says nobody drives them.
        let smc = Samples.smc(manual: false, rpm: 1900)
        let none: [String: Any] = ["fans_by": "nobody", "fans": [["by_apple": false, "error": true, "by_nobody": true],
                                                                 ["by_apple": false, "error": true, "by_nobody": true]]]
        let hot = maxCooling.merging(none) { $1 }
        let model = model(hot, smc: smc)
        #expect(model.card.tone == .red && model.card.title == "No one is driving the fans")
        // Max cooling is in the hero and under By hand: the card says only the alarm, which needs the room.
        #expect(model.card.detail == "The fans aren’t held at their maximum, and macOS can’t take them back. Restart the Mac if this lasts.")
        #expect(model.ladder.style == .would && model.ladder.level == 5 && model.level == nil)
        #expect(model.fans.map(\.control) == ["No one", "No one"])
        #expect(model.menu.tone == .red && agrees(model, hot, smc: smc))
        let blind = sensors.merging(none) { $1 }
        let silent = self.model(blind, smc: smc)
        #expect(silent.card.title == "No one is driving the fans" && silent.card.detail.hasPrefix("The fans aren’t held"))
        #expect(silent.hero.label == "No reading for 15 s")
        #expect(silent.level == nil && silent.menu.tone == .red && agrees(silent, blind, smc: smc))
    }

    // (review 6) No fancurve running: who has the fans is one reading of the SMC, classified once (`FanHandback.owner`),
    // the sentence Settings gives after Remove too, (review 13) but for an Ftst that fails to read with every fan on
    // automatic: Apple's here, no alarm, and no proof after Remove (`FanHandback.proven`). Never Apple's on a fan, a
    // count or a value it can't place. The fan rows stay the SMC sample's.
    @Test func `not running: the card says who has the fans as the SMC reads them`() {
        let smc = Samples.smc(manual: false, rpm: 1800, hottest: 60)
        func card(_ modes: [Int32], _ ftst: Int32, readable: Bool = true) -> PanelModel {
            PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: Samples.now,
                            handback: FanHandback.Reading(modes: modes, ftst: ftst, readable: readable))
        }
        // (review 9) Amber, a plain menu bar and the rows from the SMC whatever the reading: only a running fancurve knows
        // whether a fan is driven (Stats holds them as fancurve does: Ftst 1, fan 1 custom, fan 2 automatic)
        let yours = "If no app of yours is running the fans, restart the Mac: macOS takes the fans back when it starts."
        let manual = "A fan is set manually: by another app, or left by fancurve. " + yours
        let held = "macOS can’t take the fans back right now: something holds them. " + yours
        let unknown = "Can’t tell who has the fans. If they stay at a fixed speed, restart the Mac."
        for (modes, ftst, detail) in [([0, 3], 0, "Apple controls the fans."), ([0, 0], -1, "Apple controls the fans."),
                                      ([0, 0], -2, "Apple controls the fans."), ([1, 0], 0, manual), ([1, 0], 1, manual),
                                      ([1, 1], 1, "The fans are set manually: by another app, or left by fancurve. " + yours),
                                      ([0, 0], 1, held), ([3, 3], 1, "macOS drives the fans for now."), ([1, -1], 1, unknown), ([0, 7], 0, unknown),
                                      ([0], 0, unknown), ([], -1, unknown), ([0, 0], 2, unknown)] as [([Int32], Int32, String)] {
            let model = card(modes, ftst)
            #expect(model.card.tone == .amber && model.card.title == "fancurve isn’t running" && model.card.detail == detail, "\(modes) \(ftst)")
            #expect(model.menu.tone == .plain && model.menu.warning && model.fans.map(\.control) == ["Apple", "Apple"])
        }
        #expect(card([], -1, readable: false).card.detail == unknown)
        // (review 7) Before the first read, nothing about who has the fans
        #expect(PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: Samples.now).card.detail == "")
        #expect(PanelModel.empty.card.title == "fancurve isn’t running" && PanelModel.empty.card.detail == "")
        // (review 7) A Mac without fans: what the running card says, and nothing fancurve would run, however hot
        var fanless = Samples.smc(manual: false, hottest: 95)
        fanless.fans = []
        let air = PanelModel.make(status: nil, smc: fanless, fallbackCurve: .standard, now: Samples.now, handback: FanHandback.Reading(modes: [], ftst: -1))
        #expect(air.card.tone == .amber && air.card.title == "fancurve isn’t running" && air.card.detail == "This Mac has no fans.")
        #expect(air.fanless && air.fans.isEmpty && air.menu.tone == .plain)
        // A running fancurve: its own status, never the reading
        let running = PanelModel.make(status: Samples.status(Samples.v2()), smc: Samples.smc(manual: true), fallbackCurve: .standard,
                                      now: Samples.now, handback: FanHandback.Reading(modes: [0, 0], ftst: 1))
        #expect(running.card.title == "fancurve holds the fans at 4,000 rpm" && running.menu.tone == .orange)
    }

    // (10 Dec 2026, review) No fan with plausible limits, without Ftst (one fan, or every one): fancurve drives none, and
    // says so ("fans_by": "limits"). A status without the word says it fan by fan (no_limits, in error): the same card.
    private let noneFit: [[String: Any]] = [["by_apple": false, "error": true, "no_limits": true]]
    private var oneFan: SMCSample {
        SMCSample(fans: [FanReading(current: 2410, target: 0, minimum: 1350, maximum: 65535, isManual: false)], sensors: Samples.smc(manual: true).sensors)
    }

    @Test func `no fan with plausible limits: the fans stay with Apple, never held at a curve speed or by hand`() {
        let curve: [String: Any] = ["fans_by": "limits", "fans": noneFit]
        let model = model(curve, smc: oneFan)
        #expect(model.card.tone == .amber && model.card.title == "The fans stay with Apple")
        #expect(model.card.detail == "Fan 1’s limits look wrong, so fancurve leaves it to Apple.")
        #expect(model.fans.map(\.detail) == ["limits look wrong"] && model.level == nil && model.menu.tone == .plain)
        #expect(agrees(model, curve, smc: oneFan))
        // Manual mode: never "Manual: fans at 60%" with no fan driven
        let manual = sixtyPercent.merging(curve) { $1 }
        let hand = self.model(manual, smc: oneFan)
        #expect(hand.card.tone == .amber && hand.card.title == "The fans stay with Apple")
        #expect(hand.card.detail == "Fan 1’s limits look wrong, so fancurve leaves it to Apple. Manual resumes when fancurve can.")
        #expect(!hand.menu.hand && hand.menu.tone == .plain && agrees(hand, manual, smc: oneFan))
        // The same without the word, from each fan's own: one fan, and two
        for fans in [noneFit, noneFit + noneFit] {
            let smc = fans.count == 1 ? oneFan : Samples.smc(manual: false, rpm: 2410)
            let bare = sixtyPercent.merging(["fans": fans]) { $1 }
            let card = self.model(bare, smc: smc).card
            #expect(card.title == "The fans stay with Apple" && card.button == "Back to Moderate")
            #expect(card.detail == (fans.count == 1 ? "Fan 1’s limits look wrong, so fancurve leaves it to Apple."
                : "The fans’ limits look wrong, so fancurve leaves them to Apple.") + " Manual resumes when fancurve can.")
            #expect(self.model(["fans": fans], smc: smc).card.title == "The fans stay with Apple")
            // At max cooling the red card says it once, not again as a line for the fans left to Apple
            let hot = self.model(maxCooling.merging(["fans": fans]) { $1 }, smc: smc).card
            #expect(hot.title == "Max cooling: the fans stay with Apple" && hot.detail.components(separatedBy: "limits look wrong").count == 2)
        }
    }

    @Test func `the line for fans left to Apple names every fan when it is every fan`() throws {
        let one = try #require(Samples.status(["fans": noneFit]))
        #expect(PanelModel.limitsLeft(one) == "Fan 1’s limits look wrong, so fancurve leaves it to Apple.")
        let two = try #require(Samples.status(["fans": noneFit + noneFit]))
        #expect(PanelModel.limitsLeft(two) == "The fans’ limits look wrong, so fancurve leaves them to Apple.")
        let some = try #require(Samples.status(["fans": noneFit + noneFit + [["by_apple": false, "error": false]]]))
        #expect(PanelModel.limitsLeft(some) == "Some fans’ limits look wrong, so they stay with Apple.")
        let single = try #require(Samples.status(["fans": noneFit + [["by_apple": false, "error": false]]]))
        #expect(PanelModel.limitsLeft(single) == "Fan 1’s limits look wrong, so it stays with Apple.")
    }
}
