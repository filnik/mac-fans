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
        let model = model(["state": "stopped"], smc: Samples.smc(manual: false, rpm: 1357, hottest: 84.1))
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
        let model = model(
            ["profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0, "curve_level": 0,
             "target_rpm": 0])
        #expect(model.hand.caption
            == "Drag to set both fans yourself. Apple's fan control pauses until you switch back.")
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
}
