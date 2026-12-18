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

    /// What the item shows after the number, in order: the triangle alone, or the hand or the tortoise, then the cup,
    /// then the plug, then a call's "1".
    enum Sign: Sendable, Equatable { case warning, hand, quiet, cup, plug, badge }

    nonisolated static func signs(_ state: MenuBarState) -> [Sign] {
        if state.warning { return [.warning] }
        var signs: [Sign] = []
        if state.quiet { signs.append(.quiet) } else if state.hand { signs.append(.hand) }
        if state.keepAwake { signs.append(.cup) }
        if state.charger { signs.append(.plug) }
        if state.badge { signs.append(.badge) }
        return signs
    }

    /// The cup: Keep awake holds the Mac awake. The symbol Overview has always used for keeping awake.
    static let cupSymbol = KeepAwake.cup

    /// The triangle wins; a call waiting in manual mode shows both the hand and the "1". Quiet takes the hand's place.
    static func image(_ state: MenuBarState, title: NSAttributedString) -> NSImage? {
        let images: [NSImage] = signs(state).compactMap { sign in
            switch sign {
            case .warning: warningImage
            case .hand: signImage("hand.raised", title)
            case .quiet: signImage(quietSymbol, title)
            case .cup: signImage(cupSymbol, title)
            case .plug: signImage(Charger.symbol, title)
            case .badge: badgeImage
            }
        }
        guard images.count > 1 else { return images.first }
        return sideBySide(images.map { $0.isTemplate ? $0.withSymbolConfiguration(.init(paletteColors: [.labelColor])) ?? $0 : $0 })
    }

    private static func sideBySide(_ images: [NSImage]) -> NSImage {
        let gap: CGFloat = 3  // CGFloat, not Double: Xcode 26.3's compiler finds the mixed arithmetic below ambiguous
        let width = images.reduce(CGFloat(0)) { $0 + $1.size.width } + gap * CGFloat(images.count - 1)
        let size = NSSize(width: width, height: images.map(\.size.height).max() ?? 0)
        let image = NSImage(size: size, flipped: false) { _ in
            var x: CGFloat = 0
            for part in images {
                part.draw(in: NSRect(origin: NSPoint(x: x, y: (size.height - part.size.height) / 2), size: part.size))
                x += part.size.width + gap
            }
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
