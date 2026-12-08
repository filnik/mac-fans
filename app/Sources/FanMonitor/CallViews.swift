import SwiftUI

/// The question over the top of the panel while a call waits for an answer, on every tab: at its start, or when it
/// seems over.
struct CallBanner: View {
    let card: CallCard
    let t: Theme
    let answer: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "phone")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(t.manual)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title).font(.ui(13, .semibold)).foregroundStyle(t.fg).frame(minHeight: 18)
                Text(card.detail).font(.ui(12)).monospacedDigit().foregroundStyle(t.fg2)
                HStack(spacing: 8) {
                    button(card.primary, primary: true) { answer(true) }
                    button(card.secondary, primary: false) { answer(false) }
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(t.menuBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
        .shadow(color: t.menuShadow, radius: 16, y: 12)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.ui(12, primary ? .semibold : .medium)).foregroundStyle(primary ? .white : t.fg)
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(primary ? t.manualButton : t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension SettingsView {
    /// "During calls": Ask, Always or Off.
    var callsSection: some View {
        section("During calls") {
            row(height: 44) {
                Text("Quiet the fans").font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                SegmentedBar(
                    items: CallSetting.allCases.map(\.label), selected: CallSetting.allCases.firstIndex(of: model.calls) ?? 0, t: t
                ) { actions.setCalls(CallSetting.allCases[$0]) }
                .frame(width: 180)
                .disabled(model.link.isOld)
                .opacity(model.link.isOld ? 0.5 : 1)
                .accessibilityLabel("Quiet the fans during calls")
            }
        } note: {
            model.link.isOld ? String(localized: "Needs a newer fancurve.") : String(localized: "While a browser or a call app uses the microphone, the fans stay with Apple and the energy mode goes no higher than Automatic, or Low Power if the chip gets hot. Everything comes back when the call ends. Max cooling still applies.")
        }
    }
}
