import AppKit

/// Draws the menu bar item. An NSStatusItem, because MenuBarExtra renders its label as a monochrome template.
@MainActor
enum MenuBarLabel {
    static func isDark(_ button: NSStatusBarButton) -> Bool {
        button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// What the status item needs after a tick: nothing, its spoken label and tooltip alone, or to be drawn again.
    enum Change: Sendable { case none, describe, redraw }

    /// The label changes with every second of a countdown in the card, and nothing in the menu bar shows it.
    nonisolated static func change(from shown: (state: MenuBarState, dark: Bool)?, to state: MenuBarState, dark: Bool) -> Change {
        guard let shown, shown.dark == dark else { return .redraw }
        if shown.state == state { return .none }
        var relabelled = shown.state
        relabelled.accessibilityLabel = state.accessibilityLabel
        return relabelled == state ? .describe : .redraw
    }

    /// What VoiceOver reads and the tooltip: neither is drawn.
    static func describe(_ state: MenuBarState, on button: NSStatusBarButton) {
        button.toolTip = state.accessibilityLabel
        button.setAccessibilityLabel(state.accessibilityLabel)
    }

    static func apply(_ state: MenuBarState, to button: NSStatusBarButton) {
        let dark = isDark(button)
        let title = title(state, dark: dark, plain: nil)
        button.attributedTitle = title
        button.image = image(state, title: title)
        button.imagePosition = .imageTrailing
        describe(state, on: button)
    }

    /// `plain` colours the text when Apple is in control; nil leaves it to the menu bar.
    static func title(_ state: MenuBarState, dark: Bool, plain: NSColor?) -> NSAttributedString {
        let color: NSColor? = switch state.tone {
        case .plain: plain
        case .orange: dark ? NSColor(srgbRed: 1, green: 0.624, blue: 0.039, alpha: 1) : NSColor(srgbRed: 0.627, green: 0.29, blue: 0, alpha: 1)
        case .red: dark ? NSColor(srgbRed: 1, green: 0.412, blue: 0.38, alpha: 1) : NSColor(srgbRed: 0.784, green: 0.063, blue: 0.18, alpha: 1)
        case .blue: dark ? NSColor(srgbRed: 0.384, green: 0.69, blue: 1, alpha: 1) : NSColor(srgbRed: 0, green: 0.341, blue: 0.761, alpha: 1)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: state.tone == .plain ? .medium : .semibold)
        ]
        if let color { attributes[.foregroundColor] = color }
        return NSAttributedString(string: state.text, attributes: attributes)
    }

    static let warningImage = symbol("exclamationmark.triangle")

    /// The triangle wins; a call waiting in manual mode shows both the hand and the "1". Quiet takes the hand's place.
    static func image(_ state: MenuBarState, title: NSAttributedString) -> NSImage? {
        if state.warning { return warningImage }
        let hand = state.quiet ? signImage(quietSymbol, title) : state.hand ? signImage("hand.raised", title) : nil
        guard state.badge, let badge = badgeImage else { return hand }
        guard let hand else { return badge }
        return sideBySide(hand.isTemplate ? hand.withSymbolConfiguration(.init(paletteColors: [.labelColor])) ?? hand : hand, badge)
    }

    private static func sideBySide(_ left: NSImage, _ right: NSImage) -> NSImage {
        let gap: CGFloat = 3  // CGFloat, not Double: Xcode 26.3's compiler finds the mixed arithmetic below ambiguous
        let size = NSSize(width: left.size.width + gap + right.size.width, height: max(left.size.height, right.size.height))
        let image = NSImage(size: size, flipped: false) { _ in
            left.draw(in: NSRect(origin: NSPoint(x: 0, y: (size.height - left.size.height) / 2), size: left.size))
            right.draw(in: NSRect(origin: NSPoint(x: left.size.width + gap, y: (size.height - right.size.height) / 2), size: right.size))
            return true
        }
        image.isTemplate = false
        return image
    }

    /// A call waits for an answer: a red "1".
    static let badgeImage: NSImage? = {
        let image = NSImage(systemSymbolName: "1.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold).applying(.init(paletteColors: [.white, .systemRed])))
        image?.isTemplate = false
        return image
    }()

    /// Quiet: a tortoise, slow and calm. SF Symbols has had it since macOS 11.
    static let quietSymbol = "tortoise"

    /// Manual mode's hand or quiet's tortoise, in the colour of the number.
    static func signImage(_ name: String, _ title: NSAttributedString) -> NSImage? {
        guard let image = symbol(name), title.length > 0,
              let color = title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor else { return symbol(name) }
        let tinted = image.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))
        tinted?.isTemplate = false
        return tinted
    }

    private static func symbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        image?.isTemplate = true
        return image
    }
}
