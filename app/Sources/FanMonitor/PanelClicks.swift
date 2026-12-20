import CoreGraphics

/// On macOS 27 the menu bar item lives outside the app, so the monitor of outside clicks sees its clicks too.
enum PanelClicks {
    /// A close by an outside click this recent came from the same click as the item's action.
    static let sameClick: Duration = .milliseconds(300)

    enum Toggle: Equatable { case open, close, stay }

    /// A left click on the item is left to the item's action, which toggles the panel; any other click closes it.
    static func closesPanel(left: Bool, at point: CGPoint, item: CGRect?) -> Bool {
        guard left, let item else { return true }
        return !item.contains(point)
    }

    /// A click on the status item when it shows the charger badge opens Battery.
    static func badgeDestination(_ menu: MenuBarState) -> PanelTab? {
        MenuBarLabel.signs(menu).contains(.plug) ? .battery : nil
    }

    /// The item's action. A click on the item of another screen first closed the panel as an outside click: it stays closed.
    static func toggle(visible: Bool, closedOutside: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Toggle {
        if visible { return .close }
        if let closedOutside, now - closedOutside < sameClick { return .stay }
        return .open
    }
}
