import SwiftUI

enum PanelTab: String, CaseIterable {
    case overview = "Overview", sensors = "Sensors", history = "History"
}

/// The 380 × 500 panel under the menu bar item. Its size is fixed so switching tabs never resizes it.
struct PanelView: View {
    static let size = CGSize(width: 380, height: 500)

    let model: PanelModel
    let history: History
    @State var tab = PanelTab.overview
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let t = Theme.of(scheme)
        VStack(spacing: 0) {
            tabs(t).padding(EdgeInsets(top: 12, leading: 12, bottom: 0, trailing: 12))
            Group {
                switch tab {
                case .overview: OverviewView(model: model, t: t)
                case .sensors: SensorsView(model: model, t: t)
                case .history: HistoryView(model: model, history: history, t: t)
                }
            }
            .padding(EdgeInsets(top: 16, leading: 16, bottom: 0, trailing: 16))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            footer(t)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(t.panel)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
    }

    private func tabs(_ t: Theme) -> some View {
        HStack(spacing: 2) {
            ForEach(PanelTab.allCases, id: \.self) { item in
                let selected = item == tab
                Button { tab = item } label: {
                    Text(item.rawValue)
                        .font(.ui(13, selected ? .semibold : .medium))
                        .foregroundStyle(t.fg)
                        .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(t.segSel)
                                    .shadow(color: t.segShadow, radius: 1, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(t.segTrack, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func footer(_ t: Theme) -> some View {
        VStack(spacing: 0) {
            t.sep.frame(height: 0.5)
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    Circle().fill(model.footerIsWarning ? t.amber : t.green).frame(width: 7, height: 7)
                    Text(model.footer).font(.ui(11)).foregroundStyle(t.fg2).monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: 0)
                Button { NSApplication.shared.terminate(nil) } label: {
                    HStack(spacing: 8) {
                        Text("Quit").font(.ui(13, .medium)).foregroundStyle(t.fg)
                        Text("⌘Q").font(.ui(13)).foregroundStyle(t.fg2)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(t.control, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q")
            }
            .padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 12))
        }
    }
}
