import SwiftUI

/// The sections of Settings, each shown in exactly one tab.
enum SettingsSection: CaseIterable {
    case openAtLogin, language, calls, notifications, profiles, runaway, about, fanService, updates, donations, help

    var tab: SettingsTab { SettingsTab.allCases.first { $0.sections.contains(self) } ?? .general }
}

/// The tabs of Settings, in the order of the toolbar. The raw value is what `settingsTab` stores.
enum SettingsTab: String, CaseIterable {
    case general, fans, processes, about

    static let storageKey = "settingsTab"

    /// The stored tab, or General when the value is missing or unknown. "service" was a tab of its own until 0.1.1;
    /// "energy" was the tab of the profiles until Energy mode moved to the panel's Energy tab.
    init(stored: String?) {
        self = switch stored {
        case "service": .about
        case "energy": .fans
        default: stored.flatMap(SettingsTab.init(rawValue:)) ?? .general
        }
    }

    var sections: [SettingsSection] {
        switch self {
        case .general: [.openAtLogin, .language, .calls, .notifications]
        case .fans: [.profiles]
        case .processes: [.runaway]
        case .about: [.about, .fanService, .updates, .donations, .help]
        }
    }

    var title: String {
        switch self {
        case .general: String(localized: "General", comment: "A tab of Settings")
        case .fans: String(localized: "Fans")
        case .processes: String(localized: "Processes")
        case .about: String(localized: "About", comment: "A tab of Settings: the app's version, the fan service, updates, donations and help")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .fans: "fan"
        case .processes: "list.bullet.rectangle"
        case .about: "info.circle"
        }
    }
}

/// What opened Settings: the gear shows the tab last used, the others the tab of their section.
enum SettingsEntry: CaseIterable {
    /// The gear in the footer.
    case gear
    /// "Set up…" in the footer, while the fan service needs installing, approving or updating.
    case serviceSetup
    /// "Settings…" at the bottom of Overview's profile menu.
    case profileMenu

    var section: SettingsSection? {
        switch self {
        case .gear: nil
        case .serviceSetup: .fanService
        case .profileMenu: .profiles
        }
    }

    func tab(remembered: SettingsTab) -> SettingsTab { section?.tab ?? remembered }
}

/// The toolbar of Settings, as in System Settings windows: a symbol over a label, four equal items.
struct SettingsTabBar: View {
    let selected: SettingsTab
    let t: Theme
    /// ⌘1…⌘4, off while a dialog covers Settings.
    var shortcuts = true
    let pick: (SettingsTab) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(SettingsTab.allCases.enumerated()), id: \.element) { index, tab in
                Button { pick(tab) } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol).font(.system(size: 17)).frame(height: 21)
                        Text(tab.title).font(.ui(11, tab == selected ? .semibold : .medium)).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(SettingsTabStyle(on: tab == selected, t: t))
                .keyboardShortcut(shortcuts ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command) : nil)
                .accessibilityAddTraits(tab == selected ? .isSelected : [])
            }
        }
    }
}

/// The selected item looks like the selected segment of the panel's tabs; the others light up under the pointer.
private struct SettingsTabStyle: ButtonStyle {
    let on: Bool
    let t: Theme
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(on ? t.manual : t.fg2)
            .padding(.vertical, 6)
            .background {
                if on {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(t.segSel).shadow(color: t.segShadow, radius: 1, y: 1)
                } else if hovered || configuration.isPressed {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(configuration.isPressed ? t.segTrack : t.control)
                }
            }
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}
