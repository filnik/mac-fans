import SwiftUI

enum LidWords {
    static var title: String { String(localized: "Lid closed and safeguards") }
    static var sleep: String { String(localized: "Sleep") }
    static var sleepDisabled: String { String(localized: "Sleep is off for the whole Mac") }
    static var reopen: String { String(localized: "Open the lid before using Stay awake on power again.") }

    static func slept(at time: Double) -> String {
        String(localized: "Slept with the lid closed at \(Format.time(Date(timeIntervalSince1970: time))).")
    }
}

struct LidView: View, SettingsRows {
    let model: PanelModel
    let t: Theme
    let actions: PanelActions
    let back: () -> Void

    private var state: StatusV2.LidAwake? { model.lidAwake }
    private var blocked: Bool { model.lid?.sleepDisabled == true }
    private var enabled: Bool { state?.enabled == true }
    private var canSend: Bool { state != nil && model.link.takesCommands }
    private var temperature: Int { state?.threshold ?? 90 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button(action: back) {
                Label("Energy", systemImage: "chevron.left").font(.ui(12, .medium)).foregroundStyle(t.fg2)
            }
            .buttonStyle(.plain)
            Text(LidWords.title).font(.ui(18, .semibold)).foregroundStyle(t.fg)
                .accessibilityAddTraits(.isHeader)
            section("With the lid closed") {
                choice(LidWords.sleep, note: blocked ? String(localized: "Not in effect now.") : String(localized: "As macOS does."),
                       selected: !enabled && !blocked, available: canSend && enabled) { actions.setLidAwake(false) }
                if !model.fanless {
                    divider
                    choice(String(localized: "Stay awake on power"),
                           note: String(localized: "On power, the Mac stays awake even with the lid open. The display can still turn off. With the lid closed, it sleeps when unplugged. A power bank counts as power."),
                           selected: enabled, available: canSend && !blocked && !enabled && state?.latched != true) {
                        actions.setLidAwake(true)
                    }
                    divider
                    row(height: 40) {
                        Text("Only while you’re the user on screen").font(.ui(13)).foregroundStyle(t.fg)
                        Spacer(minLength: 4)
                        Text("Required").font(.ui(12, .medium)).foregroundStyle(t.fg2)
                    }
                    divider
                    threshold
                }
            }
            if blocked {
                note(LidWords.sleepDisabled + ". " + String(localized: "Quit that app, or run “sudo pmset -a disablesleep 0”."), warning: true)
            } else if !canSend && !model.fanless {
                note(String(localized: "Needs the fan service"), warning: true)
            }
            if !model.fanless {
                if let message = stateMessage { note(message, warning: (state?.level ?? 0) > 0) }
                if let slept = model.recentLidSleep { note(LidWords.slept(at: slept), warning: true) }
                note(String(localized: "Don’t close it in a bag or sleeve: it can’t cool there."), warning: true)
                note(String(localized: "If the closed Mac gets hot, Fan Monitor turns on Low Power, then asks it to sleep. If it gets dangerously hot and sleep fails, it shuts down. The Mac can also sleep if the fan service or Fan Monitor stops."))
            }
        }
        .padding(.top, 8)
    }

    private var stateMessage: String? {
        switch state?.level {
        case 3: return String(localized: "Fan Monitor asked the Mac to shut down.")
        case 2: return String(localized: "Fan Monitor asked the Mac to sleep.") + " " + LidWords.reopen
        case 1: return String(localized: "The closed Mac is hot. Fan Monitor requested Low Power.")
        default: break
        }
        if enabled {
            if model.awake.hasBattery && state?.blocked == "battery_reading" {
                return String(localized: "Waiting for a battery temperature reading.")
            }
            if state?.blocked == "assertion_failed" { return String(localized: "macOS refused to keep the Mac awake with the lid closed.") }
            if state?.regime == true { return String(localized: "Awake on power with the lid closed.") }
            if state?.armed == true { return String(localized: "Ready to stay awake when you close the lid.") }
            return String(localized: "Waiting for the lid to be open, power connected and the Mac cool.")
        }
        return nil
    }

    private var divider: some View { t.sep.frame(height: 0.5).padding(.leading, 32) }

    private var threshold: some View {
        row(height: 40) {
            Text("Sleep above").font(.ui(13)).foregroundStyle(t.fg)
            Spacer(minLength: 4)
            Menu {
                ForEach([80, 85, 90], id: \.self) { degrees in
                    Toggle("\(degrees) °C", isOn: Binding(get: { degrees == temperature }, set: { _ in actions.setLidTrip(degrees) }))
                }
            } label: {
                Label("\(temperature) °C", systemImage: "chevron.up.chevron.down")
                    .font(.ui(12, .medium)).foregroundStyle(t.fg)
            }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
        }
        .disabled(!canSend || !enabled || blocked)
        .opacity(canSend && enabled && !blocked ? 1 : 0.5)
    }

    private func choice(_ label: String, note: String, selected: Bool, available: Bool, action: @escaping () -> Void) -> some View {
        Button {
            if available { action() }
        } label: {
            row(height: 48) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13)).foregroundStyle(selected ? t.manual : t.fg3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(.ui(13)).foregroundStyle(t.fg)
                    Text(note).font(.ui(11)).foregroundStyle(t.fg2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!available && !selected)
        .opacity(available || selected ? 1 : 0.55)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text).font(.ui(11)).foregroundStyle(warning ? t.amber : t.fg2)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
    }
}
