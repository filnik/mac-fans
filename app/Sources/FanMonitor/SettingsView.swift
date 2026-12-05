import SwiftUI

/// A profile for each power source, the keep-awake switch and the fan service, behind the gear in the footer.
struct SettingsView: View {
    let model: SettingsModel
    var service = ServiceModel.hidden
    let t: Theme
    let actions: PanelActions

    private var disabled: Bool { model.link != .ready }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("Profile by power source") {
                row(height: 40) {
                    Image(systemName: "powerplug").font(.system(size: 12)).foregroundStyle(t.fg2).frame(width: 16)
                    Text("Power adapter").font(.ui(13)).foregroundStyle(t.fg)
                    Spacer(minLength: 0)
                    ProfileMenu(selected: model.ac, t: t, disabled: disabled) { actions.setProfile(.ac, $0) }
                }
                .padding(.trailing, -2)
                t.sep.frame(height: 0.5).padding(.leading, 38)
                row(height: 40) {
                    Image(systemName: "battery.50percent").font(.system(size: 12)).foregroundStyle(t.fg2).frame(width: 16)
                    Text("Battery").font(.ui(13)).foregroundStyle(t.fg)
                    Spacer(minLength: 0)
                    ProfileMenu(selected: model.battery, t: t, disabled: disabled) { actions.setProfile(.battery, $0) }
                }
                .padding(.trailing, -2)
            } note: {
                model.energyError ?? model.link.reason
                    ?? "fancurve switches profile when you plug in or unplug. The Profile menu in Overview changes the one for the power source in use."
            }
            section("Sleep") {
                row(height: 44) {
                    Text("Keep the Mac awake while it’s hot").font(.ui(13)).foregroundStyle(t.fg)
                    Spacer(minLength: 0)
                    Button { actions.setKeepAwake(!model.keepAwake) } label: {
                        Capsule().fill(model.keepAwake ? t.manualButton : t.switchOff)
                            .frame(width: 34, height: 20)
                            .overlay(alignment: model.keepAwake ? .trailing : .leading) {
                                Circle().fill(.white).frame(width: 16, height: 16).shadow(color: .black.opacity(0.28), radius: 1, y: 1)
                                    .padding(2)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .opacity(disabled ? 0.5 : 1)
                    .accessibilityLabel("Keep the Mac awake while it’s hot")
                    .accessibilityValue(model.keepAwake ? "On" : "Off")
                    .accessibilityAddTraits(.isToggle)
                }
            } note: {
                "On power adapter, while the chip averages 68 °C or more, fancurve stops idle sleep so the fans keep cooling the Mac. "
                    + "Sleeping hot is what caused the wake and sleep loop in Power Nap. The display still turns off, and normal sleep "
                    + "comes back once the chip is cool."
            }
            if service.visible {
                section("Fan service") {
                    row(height: 44) {
                        Circle().fill(service.healthy ? t.green : t.amber).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(service.title).font(.ui(13)).foregroundStyle(t.fg).lineLimit(1)
                        Spacer(minLength: 0)
                        ForEach(service.buttons, id: \.title) { button in
                            Button { actions.service(button.action) } label: {
                                Text(button.title).font(.ui(12, button.primary ? .semibold : .medium))
                                    .foregroundStyle(button.primary ? .white : t.fg)
                                    .fixedSize()
                                    .padding(.horizontal, 10)
                                    .frame(height: 24)
                                    .background(
                                        button.primary ? t.manualButton : t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(service.busy)
                            .opacity(service.busy ? 0.5 : 1)
                        }
                    }
                } note: {
                    service.note
                }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View, note: () -> String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.ui(13, .semibold)).foregroundStyle(t.fg)
            VStack(spacing: 0) { rows() }
                .background(t.group, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(t.groupBorder, lineWidth: 0.5))
            Text(note()).font(.ui(11)).lineSpacing(2).foregroundStyle(t.fg2).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private func row(height: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.leading, 12).padding(.trailing, 10)
            .frame(minHeight: height)
    }
}
