import SwiftUI

/// The 1 € question over the whole panel, drawn like the Quit dialog. Esc means Not Now.
struct DonationDialog: View {
    let t: Theme
    let answer: (DonationChoice) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let pink = scheme == .dark ? Color(.sRGB, red: 1, green: 0.42, blue: 0.6) : Color(.sRGB, red: 0.88, green: 0.24, blue: 0.48)
        ZStack {
            t.sheetDim.contentShape(Rectangle()).onTapGesture {}
            VStack(spacing: 10) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(pink)
                    .frame(width: 40, height: 40)
                    .background(pink.opacity(scheme == .dark ? 0.2 : 0.13), in: Circle())
                    .accessibilityHidden(true)
                Text("Enjoying Fan Monitor?").font(.ui(13, .bold)).foregroundStyle(t.fg).multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(String(localized: "If it’s been useful, would you like to donate 1 € to support its development? It opens PayPal in your browser.")
                     + " " + String(localized: "You can also donate any time from Settings › About › Donations."))
                    .font(.ui(11)).lineSpacing(2).foregroundStyle(t.fg2).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 6) {
                    button("Donate 1 €", hint: "Opens PayPal in your browser", primary: true, .donate)
                    button("Not Now", hint: "Asks again in a week", .notNow)
                    button("Don’t Ask Again", hint: "Never shows this again", .never)
                }
                .padding(.top, 4)
            }
            .padding(EdgeInsets(top: 18, leading: 16, bottom: 14, trailing: 16))
            .frame(width: 260)
            .background(t.menuBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
            .shadow(color: t.menuShadow, radius: 16, y: 12)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Support Fan Monitor")
        }
        .accessibilityAddTraits(.isModal)
        .modifier(EscapeKey(active: true) { answer(.notNow) })
    }

    private func button(_ title: LocalizedStringKey, hint: LocalizedStringKey, primary: Bool = false, _ choice: DonationChoice) -> some View {
        Button { answer(choice) } label: {
            Text(title)
                .font(.ui(13, primary ? .semibold : .medium))
                .foregroundStyle(primary ? .white : t.fg)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(primary ? t.manualButton : t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(hint)
    }
}
