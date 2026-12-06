import SwiftUI

enum CrashChoice { case review, dismiss, never }

struct CrashDialog: View {
    let t: Theme
    let answer: (CrashChoice) -> Void

    var body: some View {
        ZStack {
            t.sheetDim.contentShape(Rectangle()).onTapGesture {}
            VStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 24)).foregroundStyle(t.fg2)
                    .accessibilityHidden(true)
                Text(String(localized: "Fan Monitor quit unexpectedly. Send a report?"))
                    .font(.ui(13, .bold)).foregroundStyle(t.fg).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                VStack(spacing: 6) {
                    button(String(localized: "Review Report…"), .review)
                    button(String(localized: "Not Now"), .dismiss)
                    button(String(localized: "Don’t Ask Again"), .never)
                }
            }
            .padding(16).frame(width: 260)
            .background(t.menuBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
            .shadow(color: t.menuShadow, radius: 16, y: 12)
        }
        .accessibilityAddTraits(.isModal)
        .modifier(EscapeKey(active: true) { answer(.dismiss) })
    }

    private func button(_ title: String, _ choice: CrashChoice) -> some View {
        Button { answer(choice) } label: {
            Text(title).font(.ui(13, choice == .review ? .semibold : .medium))
                .foregroundStyle(choice == .review ? .white : t.fg)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(choice == .review ? t.manualButton : t.control, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain)
    }
}
