import AppKit

/// Draws the menu bar item. An NSStatusItem, because MenuBarExtra renders its label as a monochrome template.
@MainActor
enum MenuBarLabel {
    static func isDark(_ button: NSStatusBarButton) -> Bool {
        button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func apply(_ state: MenuBarState, to button: NSStatusBarButton) {
        let dark = isDark(button)
        let title = title(state, dark: dark, plain: nil)
        button.attributedTitle = title
        button.image = state.warning ? warningImage : state.hand ? handImage(title) : nil
        button.imagePosition = .imageTrailing
        button.toolTip = state.accessibilityLabel
        button.setAccessibilityLabel(state.accessibilityLabel)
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

    /// Manual mode: a hand in the colour of the number.
    static func handImage(_ title: NSAttributedString) -> NSImage? {
        guard let image = symbol("hand.raised"), title.length > 0,
              let color = title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor else { return symbol("hand.raised") }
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
