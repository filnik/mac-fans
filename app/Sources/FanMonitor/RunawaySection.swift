import SwiftUI

/// "Runaway processes" in Settings: the two switches of the memory guard.
extension SettingsView {
    static var stopCommandsTitle: String { String(localized: "Stop runaway commands") }
    static var warnAllTitle: String { String(localized: "Warn about any process whose memory explodes") }

    var runawaySection: some View {
        section("Runaway processes") {
            row(height: 44) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.stopCommandsTitle).font(.ui(13)).foregroundStyle(t.fg)
                    if runaway.memguard {
                        Text(String(localized: "memguard is already watching AI-agent commands")).font(.ui(11)).foregroundStyle(t.fg2)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
                Spacer(minLength: 0)
                SettingsSwitch(on: runaway.stopCommands, label: Self.stopCommandsTitle, disabled: runaway.delegated, t: t) {
                    actions.setRunaway(.stopCommands, !runaway.stopCommands)
                }
            }
            t.sep.frame(height: 0.5).padding(.leading, 12)
            row(height: 40) {
                Text(String(localized: "Commands to stop")).font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 4)
                Picker(String(localized: "Commands to stop"), selection: Binding(get: { runaway.scope }, set: { actions.setCommandScope($0) })) {
                    Text(String(localized: "Only commands from AI agents")).tag(CommandScope.agents)
                    Text(String(localized: "Any command")).tag(CommandScope.anyCommand)
                }
                .labelsHidden().pickerStyle(.menu).controlSize(.small)
                .fixedSize(horizontal: false, vertical: true)
            }
            t.sep.frame(height: 0.5).padding(.leading, 12)
            row(height: 44) {
                Text(Self.warnAllTitle).font(.ui(13)).foregroundStyle(t.fg).fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
                Spacer(minLength: 0)
                SettingsSwitch(on: runaway.warnAll, label: Self.warnAllTitle, t: t) { actions.setRunaway(.warnAll, !runaway.warnAll) }
            }
        } note: {
            String(localized: "Runaway means 20 GB of memory and 6 GB more than 5 seconds earlier, or 30 GB at any speed. Any command includes commands started by your shell or terminal. Apps, system processes and the agents themselves are protected. Fan Monitor must be running.")
        }
    }
}

/// The switch the design draws by hand.
struct SettingsSwitch: View {
    let on: Bool
    let label: String
    var disabled = false
    let t: Theme
    let flip: () -> Void

    var body: some View {
        Button(action: flip) {
            Capsule().fill(on ? t.manualButton : t.switchOff)
                .frame(width: 34, height: 20)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 16, height: 16).shadow(color: .black.opacity(0.28), radius: 1, y: 1).padding(2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityLabel(label)
        .accessibilityValue(on ? String(localized: "On") : String(localized: "Off"))
        .accessibilityAddTraits(.isToggle)
    }
}
