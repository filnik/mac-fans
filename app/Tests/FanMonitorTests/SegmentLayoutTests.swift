import AppKit
import Testing
@testable import FanMonitor

struct SegmentLayoutTests {
    private static func width(_ text: String, size: Double) -> Double {
        ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width)
    }

    /// The labels of these keys in one language, from the catalog.
    private static func labels(_ keys: [String], _ language: String) throws -> [String] {
        try keys.map { key in try #require(LocalizationTests.entries.first { $0.key == key }?.texts[language]?.first) }
    }

    /// The room beside each label in a bar this wide.
    private static func paddings(_ labels: [String], bar: Double, size: Double) -> [Double] {
        let texts = labels.map { width($0, size: size) }
        let total = bar - 4 - SegmentLayout.spacing * Double(labels.count - 1)
        let widths = SegmentLayout.widths(labels: texts, total: total)
        #expect(abs(widths.reduce(0, +) - total) < 0.001)
        return zip(widths, texts).map { ($0 - $1) / 2 }
    }

    @Test(arguments: ["en", "it", "fr", "de"])
    func `every tab keeps room beside its label with and without Battery`(_ language: String) throws {
        let tabs = ["Overview", "Energy", "Battery", "History", "Processes"], bar = PanelView.size.width - 24
        #expect(try Self.paddings(Self.labels(tabs, language), bar: bar, size: 13).allSatisfy { $0 >= 7 })
        #expect(try Self.paddings(Self.labels(tabs.filter { $0 != "Battery" }, language), bar: bar, size: 13).allSatisfy { $0 >= 9.99 })
    }

    @Test(arguments: ["en", "it", "fr", "de"])
    func `the short bars keep room beside their labels too`(_ language: String) throws {
        #expect(try Self.paddings(Self.labels(["Now", "Over time"], language), bar: 176, size: 12).allSatisfy { $0 >= 7 })
        #expect(try Self.paddings(Self.labels(["Power", "Battery"], language), bar: 176, size: 12).allSatisfy { $0 >= 7 })
        #expect(try Self.paddings(Self.labels(["Ask", "Always", "calls.off"], language), bar: 180, size: 11).allSatisfy { $0 >= 7 })
    }

    @Test func `segments are equal while every label fits its share`() {
        #expect(SegmentLayout.widths(labels: [20, 50, 60], total: 300) == [100, 100, 100])
    }

    @Test func `a long label takes the room it needs and the others share the rest`() {
        #expect(SegmentLayout.widths(labels: [80, 20, 30], total: 200) == [100, 50, 50])
        #expect(SegmentLayout.widths(labels: [90, 60, 10], total: 220) == [110, 80, 30])
    }

    @Test func `without room for the whole padding every label gets the same smaller one`() {
        #expect(SegmentLayout.widths(labels: [80, 40, 30], total: 180) == [90, 50, 40])
        #expect(SegmentLayout.widths(labels: [], total: 100).isEmpty)
    }
}
