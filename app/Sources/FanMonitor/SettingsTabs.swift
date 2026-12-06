import SwiftUI

/// The sections of Settings, each shown in exactly one tab.
enum SettingsSection: CaseIterable {
    case language, sleep, calls, profiles, energyMode, runaway, fanService, updates, about, donations, help

    var tab: SettingsTab { SettingsTab.allCases.first { $0.sections.contains(self) } ?? .general }
}

/// The tabs of Settings, in the order of the toolbar. The raw value is what `settingsTab` stores.
enum SettingsTab: String, CaseIterable {
    case general, energy, processes, service, about

    static let storageKey = "settingsTab"

    /// The stored tab, or General when the value is missing or unknown.
    init(stored: String?) { self = stored.flatMap(SettingsTab.init(rawValue:)) ?? .general }

    var sections: [SettingsSection] {
        switch self {
        case .general: [.language, .sleep, .calls]
        case .energy: [.profiles, .energyMode]
        case .processes: [.runaway]
        case .service: [.fanService, .updates]
        case .about: [.about, .donations, .help]
        }
    }

    var title: String {
        switch self {
        case .general: String(localized: "General", comment: "A tab of Settings")
        case .energy: String(localized: "Energy")
        case .processes: String(localized: "Processes")
        case .service: String(localized: "Service", comment: "A tab of Settings: the fan service and updates")
        case .about: String(localized: "About", comment: "A tab of Settings: the app's version, donations and help")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .energy: "bolt"
        case .processes: "list.bullet.rectangle"
        case .service: "wrench.and.screwdriver"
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

/// The toolbar of Settings, as in System Settings windows: a symbol over a label, five equal items.
struct SettingsTabBar: View {
    let selected: SettingsTab
    let t: Theme
    /// ⌘1…⌘5, off while a dialog covers Settings.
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
