import CoreGraphics
import Testing
@testable import FanMonitor

/// Which mouse-downs in other apps close the panel: on macOS 27 they include the clicks on the menu bar item.
struct PanelClicksTests {
    private let item = CGRect(x: 1196, y: 1084, width: 37, height: 33)

    @Test func `a left click on the item is left to its action and does not close the panel`() {
        #expect(!PanelClicks.closesPanel(left: true, at: CGPoint(x: 1214.5, y: 1100.5), item: item))
        #expect(!PanelClicks.closesPanel(left: true, at: CGPoint(x: item.minX, y: item.minY), item: item))
    }

    @Test func `a left click beside the item or anywhere else closes the panel`() {
        #expect(PanelClicks.closesPanel(left: true, at: CGPoint(x: item.maxX + 1, y: 1100.5), item: item))
        #expect(PanelClicks.closesPanel(left: true, at: CGPoint(x: 1514.5, y: 717), item: item))
    }

    @Test func `a right click closes the panel even on the item because the item has no action for it`() {
        #expect(PanelClicks.closesPanel(left: false, at: CGPoint(x: 1214.5, y: 1100.5), item: item))
    }

    @Test func `without the item frame every click closes the panel`() {
        #expect(PanelClicks.closesPanel(left: true, at: CGPoint(x: 1214.5, y: 1100.5), item: nil))
    }
}

/// The item's action after the outside-click monitor may have closed the panel for the same click.
struct PanelToggleTests {
    private let now = ContinuousClock.now

    @Test func `a click on the item opens the closed panel and closes the open one`() {
        #expect(PanelClicks.toggle(visible: false, closedOutside: nil, now: now) == .open)
        #expect(PanelClicks.toggle(visible: true, closedOutside: nil, now: now) == .close)
        #expect(PanelClicks.toggle(visible: true, closedOutside: now - .milliseconds(5), now: now) == .close)
    }

    @Test func `a panel closed by the same click on another screen stays closed`() {
        #expect(PanelClicks.toggle(visible: false, closedOutside: now - .milliseconds(5), now: now) == .stay)
        #expect(PanelClicks.toggle(visible: false, closedOutside: now - PanelClicks.sameClick + .milliseconds(1), now: now) == .stay)
    }

    @Test func `a panel closed by an earlier click opens again`() {
        #expect(PanelClicks.toggle(visible: false, closedOutside: now - PanelClicks.sameClick, now: now) == .open)
        #expect(PanelClicks.toggle(visible: false, closedOutside: now - .seconds(2), now: now) == .open)
    }
}
