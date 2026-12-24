import SwiftUI

enum EnergyWords {
    static func hotNote(hasBattery: Bool, paused: Bool) -> String {
        guard hasBattery else { return String(localized: "At 68 °C or more, so the fans can cool it.") }
        let note = String(localized: "At 68 °C or more, so the fans can cool it. On battery, above 20%.")
        return paused ? String(localized: "Paused: the battery is at 20% or less.") + " " + note : note
    }

    static func hotDetails(hasBattery: Bool) -> String {
        hasBattery
            ? String(localized: "While the chip is hot, 68 °C or more on average for half a minute, the Mac doesn’t go to sleep on its own, so the fans can keep cooling it. A Mac that goes to sleep hot can end up waking and sleeping over and over. The screen still turns off, and the Mac sleeps as usual once it has cooled down. On battery, only above 20% charge.")
            : String(localized: "While the chip is hot, 68 °C or more on average for half a minute, the Mac doesn’t go to sleep on its own, so the fans can keep cooling it. A Mac that goes to sleep hot can end up waking and sleeping over and over. The screen still turns off, and the Mac sleeps as usual once it has cooled down.")
    }

    static func modeNote(hasBattery: Bool) -> String {
        hasBattery
            ? String(localized: "The same setting as in System Settings › Battery. During a call, fancurve keeps it no higher than Automatic on the current power source.")
            : String(localized: "During a call, fancurve keeps the energy mode no higher than Automatic.")
    }
}

/// The Energy tab: Keep awake, what keeps the Mac awake while it is hot, and macOS's energy mode for each power source.
struct EnergyView: View, SettingsRows {
    let model: PanelModel
    let t: Theme
    let actions: PanelActions
    @State private var infoOpen: Bool
    var openLid: () -> Void

    /// `infoOpen`: the hot rule's full note starts open, as the previews show it.
    init(model: PanelModel, t: Theme, actions: PanelActions, infoOpen: Bool = false, openLid: @escaping () -> Void = {}) {
        self.model = model
        self.t = t
        self.actions = actions
        self.openLid = openLid
        _infoOpen = State(initialValue: infoOpen)
    }

    private var disabled: Bool { !model.link.takesCommands }
    private var settings: SettingsModel { model.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            keepAwake
            if model.hasLid { lidRow }
            hotRule
                .zIndex(1)
            energyMode
        }
    }

    private var lidRow: some View {
        group {
            Button(action: openLid) {
                row(height: 40) {
                    Text(LidWords.title).font(.ui(13)).foregroundStyle(t.fg)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if model.sleepDisabled {
                        Text(LidWords.sleepDisabled).font(.ui(12)).foregroundStyle(t.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if model.showsLidAwakeControls {
                        Text(model.lidAwake?.enabled == true ? String(localized: "Awake on power") : LidWords.sleep)
                            .font(.ui(12)).foregroundStyle(t.fg2)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(t.fg3)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Keep awake, the app's own

    private var keepAwake: some View {
        let awake = model.awake
        return section("Keep awake") {
            keepAwakeRow(awake)
            if awake.choice != .off {
                let options = awake.options
                subRow(String(localized: "Only while the screen is locked"), on: options.onlyLocked) { actions.awakeSet(.onlyLocked(!options.onlyLocked)) }
                if !options.onlyLocked {
                    subRow(String(localized: "Keep the display on too"), on: options.display) { actions.awakeSet(.display(!options.display)) }
                }
                subRow(String(localized: "Only while I’m the user on screen"), on: options.userOnScreen) { actions.awakeSet(.userOnScreen(!options.userOnScreen)) }
                if awake.hasBattery { floorRow(options.floor) }
            }
        }
    }

    private func keepAwakeRow(_ awake: KeepAwake.Snapshot) -> some View {
        let title = String(localized: "Keep the Mac awake")
        let value = KeepAwake.Words.title(awake.choice)
        let paused = awake.hasBattery && awake.state == .paused(.battery)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(title).font(.ui(13)).foregroundStyle(t.fg)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if awake.choice != .off {
                    Button { actions.awakeChoose(.off) } label: {
                        Text("Turn Off").font(.ui(12, .medium)).foregroundStyle(t.fg)
                            .padding(.horizontal, 10).frame(height: 24)
                            .background(t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Menu {
                    ForEach(Array(KeepAwake.Choice.menu.enumerated()), id: \.offset) { _, choice in
                        if choice == .m15 || choice == .untilOff { Divider() }
                        Toggle(KeepAwake.Words.title(choice), isOn: Binding(get: { choice == awake.choice }, set: { _ in actions.awakeChoose(choice) }))
                    }
                } label: { menuLabel(value) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Text(verbatim: "\(title): \(value)"))
            }
            .frame(minHeight: 24)
            if paused {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 10)).foregroundStyle(t.amber).padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(KeepAwake.Words.paused(floor: awake.options.floor)).font(.ui(11)).foregroundStyle(t.amber)
                }
            }
            Text(KeepAwake.Words.caption(awake)).font(.ui(11)).lineSpacing(1.5)
                .foregroundStyle(awake.isOn ? t.manual : t.fg2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, 4)
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 9, trailing: 8))
    }

    private func menuLabel(_ text: String) -> some View {
        HStack(spacing: 6) {
            Text(text).font(.ui(12, .medium))
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
        }
        .foregroundStyle(t.fg)
        .padding(.leading, 9).padding(.trailing, 6)
        .frame(height: 24)
        .background(t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
    }

    private func subRow(_ label: String, on: Bool, flip: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            t.sep.frame(height: 0.5).padding(.leading, 28)
            HStack(spacing: 10) {
                Text(label).font(.ui(13)).foregroundStyle(t.fg).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(action: flip) {
                    Capsule().fill(on ? t.manualButton : t.switchOff)
                        .frame(width: 26, height: 15)
                        .overlay(alignment: on ? .trailing : .leading) {
                            Circle().fill(.white).frame(width: 11, height: 11).shadow(color: .black.opacity(0.28), radius: 1, y: 1).padding(2)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityValue(on ? String(localized: "On") : String(localized: "Off"))
                .accessibilityAddTraits(.isToggle)
            }
            .padding(.leading, 28).padding(.trailing, 12)
            .frame(minHeight: 34)
        }
    }

    private func floorRow(_ floor: Int) -> some View {
        let label = String(localized: "On battery, stop at")
        let value = KeepAwake.Words.floor(floor)
        return VStack(spacing: 0) {
            t.sep.frame(height: 0.5).padding(.leading, 28)
            HStack(spacing: 10) {
                Text(label).font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                Menu {
                    ForEach(KeepAwake.Options.floors, id: \.self) { percent in
                        Toggle(KeepAwake.Words.floor(percent), isOn: Binding(get: { percent == floor }, set: { _ in actions.awakeSet(.floor(percent)) }))
                    }
                } label: { menuLabel(value) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Text(verbatim: "\(label): \(value)"))
            }
            .padding(.leading, 28).padding(.trailing, 8)
            .frame(minHeight: 34)
        }
    }

    static var hotTitle: String { String(localized: "Keep the Mac awake while it’s hot") }

    private var hotRule: some View {
        let note = EnergyWords.hotNote(hasBattery: model.awake.hasBattery, paused: settings.keepAwake && settings.keepAwakeBatteryLow)
        let label = String(localized: "About keeping the Mac awake while it’s hot")
        return VStack(alignment: .leading, spacing: 8) {
            group {
                row(height: 44) {
                    Text(Self.hotTitle).font(.ui(13)).foregroundStyle(t.fg)
                    Spacer(minLength: 0)
                    SettingsSwitch(on: settings.keepAwake, label: Self.hotTitle, t: t) { actions.setKeepAwake(!settings.keepAwake) }
                }
                .opacity(disabled ? 0.5 : 1)
                .disabled(disabled)
            }
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 6) {
                    Text(note)
                        .font(.ui(11)).lineSpacing(2).foregroundStyle(t.fg2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { infoOpen.toggle() } label: {
                        Image(systemName: "info.circle").font(.system(size: 12)).foregroundStyle(t.fg2)
                            .frame(width: 16, height: 16)
                            .background(infoOpen ? t.control : .clear, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(label)
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(infoOpen ? .isSelected : [])
                }
                // A zero-height line under the note: the full note hangs from it, over what follows.
                Color.clear.frame(height: 0).overlay(alignment: .topTrailing) {
                    if infoOpen { infoNote.offset(x: 6, y: 8) }
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var infoNote: some View {
        Text(EnergyWords.hotDetails(hasBattery: model.awake.hasBattery))
            .font(.ui(12)).lineSpacing(2).foregroundStyle(t.fg)
            .fixedSize(horizontal: false, vertical: true)
            .padding(EdgeInsets(top: 11, leading: 13, bottom: 12, trailing: 13))
            .frame(width: 300, alignment: .leading)
            .background(t.menuBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
            .shadow(color: t.menuShadow, radius: 12, y: 8)
            .onTapGesture { infoOpen = false }
    }

    /// macOS's energy mode for each available power source, whatever the fan profile is.
    private var energyMode: some View {
        let title = String(localized: "Energy mode")
        return section("Energy mode") {
            ForEach(model.energyRows, id: \.source) { energy in
                let source = energy.source == .ac ? String(localized: "Power adapter") : String(localized: "Battery")
                let off = disabled || !settings.energyAvailable || energy.mode == nil
                if energy.source == .battery { t.sep.frame(height: 0.5).padding(.leading, 38) }
                row(height: 40) {
                    Image(systemName: energy.source == .ac ? "powerplug" : "battery.50percent").font(.system(size: 12)).foregroundStyle(t.fg2)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source).font(.ui(13)).foregroundStyle(t.fg)
                        if let caption = energy.caption { Text(caption).font(.ui(11)).lineSpacing(1.5).foregroundStyle(t.fg2) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, energy.caption == nil ? 0 : 8)
                    Spacer(minLength: 0)
                    Menu {
                        ForEach(energy.modes, id: \.self) { mode in
                            Toggle(EnergyRow.name(mode), isOn: Binding(get: { mode == energy.choice }, set: { _ in actions.setEnergyMode(energy.source, mode) }))
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(energy.mode.map(EnergyRow.name) ?? "—").font(.ui(12, .medium))
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
                        }
                        .foregroundStyle(off ? t.fg3 : t.fg)
                        .padding(.leading, 9).padding(.trailing, 6)
                        .frame(height: 24)
                        .background(t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .disabled(off)
                    .accessibilityLabel(Text(verbatim: "\(title), \(source): \(energy.mode.map(EnergyRow.name) ?? "—")"))
                }
                .padding(.trailing, -2)
            }
        } note: {
            settings.energyError ?? settings.link.reason ?? (settings.energyAvailable ? nil : String(localized: "Needs a newer fancurve."))
                ?? EnergyWords.modeNote(hasBattery: model.awake.hasBattery)
        }
    }
}
