import Testing
@testable import FanMonitor

struct ShownSpeedTests {
    private func fan(_ current: Double, of maximum: Double) -> FanReading {
        FanReading(current: current, target: maximum, minimum: 1350, maximum: maximum, isManual: true)
    }

    @Test func `a reading less than 1 percent over the maximum shows as the maximum`() {
        #expect(fan(5359, of: 5349).shownCurrent == 5349)
        #expect(fan(5784, of: 5777).shownCurrent == 5777)
        #expect(fan(5049, of: 5000).shownCurrent == 5000 && fan(5049.9, of: 5000).shownCurrent == 5000)
    }

    @Test func `from 1 percent over the maximum the real reading shows`() {
        #expect(fan(5050, of: 5000).shownCurrent == 5050 && fan(5051, of: 5000).shownCurrent == 5051)
        #expect(fan(7000, of: 5777).shownCurrent == 7000)
    }

    @Test func `a reading up to the maximum does not change`() {
        for current in [0.0, 1350, 5340, 5348.9, 5349] { #expect(fan(current, of: 5349).shownCurrent == current) }
    }

    @Test func `without a valid maximum the reading does not change`() {
        #expect(fan(2000, of: 0).shownCurrent == 2000 && fan(0, of: 0).shownCurrent == 0)
        #expect(fan(503, of: 500).shownCurrent == 503)
        #expect(fan(2000, of: 65535).shownCurrent == 2000)
    }

    @Test func `the fan table shows the maximum and the reading keeps the real value`() {
        let smc = SMCSample(fans: [fan(5359, of: 5349), fan(5784, of: 5777)], sensors: Samples.smc(manual: true).sensors)
        let model = PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: Samples.now)
        #expect(model.fans.map(\.current) == model.fans.map(\.maximum))
        #expect(model.fans.map(\.current) == [Format.rpm(5349), Format.rpm(5777)])
        #expect(smc.fans.map(\.current) == [5359, 5784])
    }
}
