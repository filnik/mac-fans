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

    @Test func `red in an emergency`() {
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
        #expect(model.card.detail == "fancurve takes over when the average reaches 68 °C.")
        #expect(model.fans[0].detail == "automatic")
    }

    @Test func `emergency`() {
        let model = model(["average": 101.2, "reading": 105.8, "level": 6, "target_rpm": -1, "reason": "emergency"])
        #expect(model.card.tone == .red)
        #expect(model.card.title == "Emergency: fans at maximum")
        #expect(model.card.detail == "The chip read 105 °C or more twice in a row. Maximum until it reads below 100 °C.")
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
