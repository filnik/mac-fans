import SwiftUI

/// The group and the row Settings and the Energy tab share: a title, a rounded group of rows, a note under it.
@MainActor
protocol SettingsRows {
    var t: Theme { get }
}

extension SettingsRows {
    /// `report`: the note ends with "Report…".
    func section(
        _ title: LocalizedStringResource, report: Bool = false, noteDetail: AttributedString? = nil,
        @ViewBuilder rows: () -> some View, note: () -> String = { "" }
    ) -> some View {
        let text = note()
        return VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: title)).font(.ui(13, .semibold)).foregroundStyle(t.fg)
            group(rows)
            if !text.isEmpty {
                let detail = noteDetail.map { AttributedString("\n") + $0 } ?? AttributedString()
                Text(ReportLink.text(text, linked: report) + detail).font(.ui(11)).lineSpacing(2).foregroundStyle(t.fg2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    /// The rounded box around the rows.
    func group(@ViewBuilder _ rows: () -> some View) -> some View {
        VStack(spacing: 0) { rows() }
            .background(t.group, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(t.groupBorder, lineWidth: 0.5))
    }

    func row(height: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.leading, 12).padding(.trailing, 10)
            .frame(minHeight: height)
    }

    /// The label of a row's menu: the value, then the chevrons.
    func menuLabel(_ text: String) -> some View {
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
}
