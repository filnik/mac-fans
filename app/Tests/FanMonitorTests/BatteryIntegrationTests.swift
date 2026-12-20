import AppKit
import Foundation
import Testing
@testable import FanMonitor

struct PowerRingTests {
    private func record(_ time: Double, _ powers: [Float], percent: UInt8, plug: UInt8) -> [UInt8] {
        RingBuilder.bytes(time) + powers.flatMap { RingBuilder.bytes($0) } + [percent, plug] + [UInt8](repeating: 0, count: 6)
    }

    @Test func `the power reader accepts true zero and signed watts and handles missing fields independently`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent(RingFile.powerName)
        let reader = RingReader()
        let ac = record(60, [30, 45, -15, 30], percent: 60, plug: 1)
        let battery = record(120, [0, 12, -12, .nan], percent: 59, plug: 0)
        let partial = record(300, [.nan, -.infinity, -8, 900], percent: 255, plug: 255)
        let file = RingBuilder.file(magic: "FP1M", recordSize: 32, capacity: 10_080, records: [ac, battery, partial])
        #expect(await reader.power(in: folder) == .ready([]))
        try file.write(to: path)
        #expect(await reader.power(in: folder) == .ready([
            PowerHistoryRecord(time: 60, powerIn: 30, load: 45, battery: -15, rated: 30, percent: 60, pluggedIn: true),
            PowerHistoryRecord(time: 120, powerIn: 0, load: 12, battery: -12, rated: nil, percent: 59, pluggedIn: false),
            PowerHistoryRecord(time: 300, powerIn: nil, load: nil, battery: -8, rated: nil, percent: nil, pluggedIn: nil),
        ]))
        // A bad file must report the error even if the previous good file was empty or still cached.
        try file.dropLast().write(to: path, options: .atomic)
        #expect(await reader.power(in: folder) == .failed)
        try file.write(to: path, options: .atomic)
        guard case .ready(let recovered) = await reader.power(in: folder) else { Issue.record("expected ready after replacing short file"); return }
        #expect(recovered.count == 3)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: folder.appendingPathComponent("missing"))
        #expect(await reader.power(in: folder) == .failed)
    }

    @Test func `a backward clock step keeps older readings and breaks the trace and recovery`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent(RingFile.powerName)
        let reader = RingReader()
        func sample(_ time: Double, _ percent: UInt8) -> [UInt8] {
            record(time, [30, 45, -15, 65], percent: percent, plug: 1)
        }
        let original = [sample(60, 90), sample(120, 80), sample(180, 65), sample(720, 99), sample(780, 99), sample(840, 99)]
        func ring(_ records: [[UInt8]]) -> Data {
            RingBuilder.file(magic: "FP1M", recordSize: 32, capacity: 10_080, records: records)
        }
        try ring(original).write(to: path)
        guard case .ready(let first) = await reader.power(in: folder) else {
            Issue.record("expected power samples before the clock step")
            return
        }
        let now = Date(timeIntervalSince1970: 240)
        let before = PowerHistorySeries(range: .tenMinutes, now: now, records: first)
        #expect(before.points.map(\.record.time) == [60, 120, 180])

        let corrected = ring(original + [sample(180, 85), sample(240, 84)])
        let file = try FileHandle(forWritingTo: path)
        defer { try? file.close() }
        let offset = RingFile.headerSize + original.count * RingFile.powerRecordSize
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: corrected[offset..<(offset + 2 * RingFile.powerRecordSize)])
        try file.seek(toOffset: 0)
        try file.write(contentsOf: corrected.prefix(RingFile.headerSize))

        guard case .ready(let records) = await reader.power(in: folder) else {
            Issue.record("expected power samples after the clock step")
            return
        }
        let fresh = RingReader()
        #expect(await fresh.power(in: folder) == .ready(records))
        let chart = PowerHistorySeries(range: .tenMinutes, now: now, records: records)
        #expect(chart.points.map(\.record.time) == [60, 120, 180, 240])
        #expect(chart.points.map(\.record.percent) == [90, 80, 85, 84])
        if chart.points.count == 4 {
            #expect(!chart.points[2].follows(chart.points[1]))
            #expect(chart.points[3].follows(chart.points[2]))
        }
        #expect(chart.index(at: 1) == 3)
        #expect(chart.summary.drain?.amount == 10)
        #expect(chart.summary.recovery == nil)
        #expect(chart.summary.net == -6)
    }

    @Test func `the power ring wraps and rejects a different version or capacity`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent(RingFile.powerName)
        let reader = RingReader()
        let samples = (1...10_081).map { record(Double($0 * 60), [0, 12, -12, .nan], percent: 100, plug: 0) }
        try RingBuilder.file(magic: "FP1M", recordSize: 32, capacity: 10_080, records: samples).write(to: path)
        guard case .ready(let valid) = await reader.power(in: folder) else { Issue.record("expected wrapped ring"); return }
        #expect(valid.count == 10_080)
        #expect(valid.first?.time == 120)
        #expect(valid.last?.time == 604_860)
        try RingBuilder.file(magic: "FP1M", recordSize: 32, capacity: 10_080, records: [], version: 2).write(to: path, options: .atomic)
        #expect(await reader.power(in: folder) == .failed)
        try RingBuilder.file(magic: "FP1M", recordSize: 32, capacity: 1, records: []).write(to: path, options: .atomic)
        #expect(await reader.power(in: folder) == .failed)
    }
}

struct BatteryTabTests {
    @Test func `Battery appears only with supported live telemetry and goes back to Overview if lost`() {
        #expect(PanelTab.visible(charger: .good) == [.overview, .energy, .battery, .history, .processes])
        #expect(PanelTab.visible(charger: .unavailable).contains(.battery))
        #expect(PanelTab.visible(charger: .absent) == [.overview, .energy, .history, .processes])
        #expect(PanelTab.battery.available(charger: .absent) == .overview)
        #expect(PanelTab.battery.available(charger: .unavailable) == .battery)
        #expect(PanelTab.history.available(charger: .absent) == .history)
    }

    @MainActor @Test func `each localized tab label fits with all five tabs visible and selected weight`() throws {
        let count = CGFloat(PanelTab.allCases.count)
        // 12 pt outer insets, 2 pt track padding, and 2 pt between segments.
        let width = (PanelView.size.width - 24 - 4 - 2 * (count - 1)) / count
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        for tab in ["Overview", "Energy", "Battery", "History", "Processes"] {
            let entry = try #require(LocalizationTests.entries.first { $0.key == tab })
            for language in ["en"] + LocalizationTests.languages {
                let label = try #require(entry.texts[language]?.first)
                #expect((label as NSString).size(withAttributes: [.font: font]).width <= width, "\(label) in \(language)")
            }
        }
    }

    @Test func `the charger line and plug badge lead to Battery and Keep awake leads to Energy`() {
        #expect(PanelModel.StatusLine.chargerNotEnough.destination == .battery)
        #expect(PanelModel.StatusLine.keepAwakeWaiting.destination == .energy)
        #expect(PanelModel.StatusLine.holdingHot.destination == .energy)
        #expect(PanelModel.StatusLine.fanNotTurning("Fan 1").destination == nil)
        var menu = MenuBarState(text: "84°", tone: .orange, warning: false, accessibilityLabel: "", charger: true)
        #expect(PanelClicks.badgeDestination(menu) == .battery)
        menu.warning = true
        #expect(PanelClicks.badgeDestination(menu) == nil)
    }

    @MainActor @Test func `an external charger shortcut waits for the panel to handle it`() {
        let store = MonitorStore()
        store.openBattery()
        #expect(store.batteryRequests == 1)
        store.actions.handledBatteryRequest()
        #expect(store.batteryRequests == 0)
    }

    @Test func `only removal of the approved bundled service requests the power history purge`() async throws {
        let daemon = try FakeDaemon { _ in "ok" }
        let client = DaemonClient(path: daemon.path)
        await ServiceController.purgePowerHistory(before: .legacy, client: client)
        await ServiceController.purgePowerHistory(before: .needsApproval, client: client)
        #expect(daemon.requests.isEmpty)
        await ServiceController.purgePowerHistory(before: .enabled, client: client)
        #expect(daemon.requests == ["purge-power-history"])
    }
}
