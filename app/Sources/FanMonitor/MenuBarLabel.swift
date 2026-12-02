import AppKit

/// Draws the menu bar item. An NSStatusItem, because MenuBarExtra renders its label as a monochrome template.
@MainActor
enum MenuBarLabel {
    static func apply(_ state: MenuBarState, to button: NSStatusBarButton) {
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        button.attributedTitle = title(state, dark: dark, plain: nil)
        button.image = state.warning ? warningImage : nil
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
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: state.tone == .plain ? .medium : .semibold)
        ]
        if let color { attributes[.foregroundColor] = color }
        return NSAttributedString(string: state.text, attributes: attributes)
    }

    static let warningImage: NSImage? = {
        let image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        image?.isTemplate = true
        return image
    }()
}
