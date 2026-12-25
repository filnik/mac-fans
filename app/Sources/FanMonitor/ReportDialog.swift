import AppKit
import Observation
import SwiftUI

enum ReportAction: Sendable { case github, copy, save, cancel }

/// The report sheet over the panel. `inputs` is nil while they are being read.
struct ReportSheet: Sendable, Equatable {
    var inputs: DiagnosticInputs?
    /// What the last action did, shown above the buttons.
    var message: String?
    /// Once something was copied, saved or opened, Cancel reads Done.
    var acted = false
    /// The save panel is open: Esc belongs to it.
    var saving = false

    /// What the filter takes out, and no more than that: the rest is the user's to read.
    static var promise: String {
        String(localized: "Nothing is sent until you choose. Your home folder’s path, user and computer names, serial numbers and UUIDs are removed: read the rest before you send it.")
    }

    /// What the dialog shows, and what Open GitHub Issue, Copy and Save take: nil while the inputs are being read.
    func preview(description: String) -> ReportPreview? {
        inputs.map {
            ReportPreview(title: DiagnosticReport.title($0, description: description), body: DiagnosticReport.text($0, description: description))
        }
    }
}

/// The report as the user sees it before sending: the issue's title and its text.
struct ReportPreview: Sendable, Equatable {
    var title: String
    var body: String
}

/// Builds the report when the sheet opens and does what the user picks. Nothing leaves the Mac before that click, and
/// even then only through the browser, the clipboard or a file the user chooses.
@MainActor
@Observable
final class ReportController {
    private(set) var sheet: ReportSheet?
    /// Shows the save panel for the text and reports whether it was saved; set by the app, which owns the panel window.
    @ObservationIgnored var save: (_ text: String, _ name: String, _ done: @escaping @MainActor (Result<Bool, any Error>) -> Void) -> Void =
        { _, _, done in done(.success(false)) }
    @ObservationIgnored private let sources: DiagnosticSources
    @ObservationIgnored private let open: (URL) -> Void
    @ObservationIgnored private let copy: (String) -> Void
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(
        sources: DiagnosticSources, open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        copy: @escaping (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    ) {
        (self.sources, self.open, self.copy) = (sources, open, copy)
    }

    func show(crash: CrashSummary? = nil) {
        guard sheet == nil else { return }
        sheet = ReportSheet()
        reading = Task { [sources] in
            let inputs = await Task.detached { await DiagnosticReport.gather(sources, selectedCrash: crash) }.value
            if !Task.isCancelled, sheet != nil { sheet?.inputs = inputs }
        }
    }

    func close() {
        reading?.cancel()
        reading = nil
        sheet = nil
    }

    func perform(_ action: ReportAction, description: String) {
        guard action != .cancel else { return close() }
        guard let inputs = sheet?.inputs, let preview = sheet?.preview(description: description), sheet?.saving == false else { return }
        let text = preview.body
        switch action {
        case .cancel:
            close()
        case .copy:
            copy(text)
            done(String(localized: "Copied to the clipboard."))
        case .github:
            let link = GitHubIssue.link(
                title: preview.title, full: text, short: DiagnosticReport.text(inputs, description: description, full: false))
            if link.needsClipboard { copy(text) }
            open(link.url)
            done(link.needsClipboard ? String(localized: "The full report is on the clipboard: paste it into the issue.")
                : String(localized: "The issue is open in your browser: submit it there."))
        case .save:
            sheet?.saving = true
            save(text, DiagnosticReport.fileName(.now)) { [weak self] result in
                self?.sheet?.saving = false
                switch result {
                case .success(true): self?.done(String(localized: "Saved."))
                case .success(false): break
                case .failure(let error): self?.sheet?.message = String(localized: "Couldn’t save the report: \(error.localizedDescription)")
                }
            }
        }
    }

    private func done(_ message: String) {
        sheet?.message = message
        sheet?.acted = true
    }
}

/// "Report…" at the end of a text, where the panel shows a problem. PanelView opens the sheet for its URL.
enum ReportLink {
    static let url = URL(string: "fanmonitor:report")!

    static func text(_ text: String, linked: Bool) -> AttributedString {
        var result = AttributedString(text)
        guard linked else { return result }
        var link = AttributedString(String(localized: "Report…", comment: "Link that opens Report a Problem"))
        link.link = url
        result += AttributedString("\u{A0}") + link
        return result
    }
}

/// The exact report, the user's own words on top, and the ways out: GitHub, the clipboard, a file. Drawn like the
/// Quit dialog; Esc means Cancel.
struct ReportDialog: View {
    let sheet: ReportSheet
    let t: Theme
    let act: (ReportAction, String) -> Void
    @State private var description: String

    init(sheet: ReportSheet, t: Theme, description: String = "", act: @escaping (ReportAction, String) -> Void) {
        (self.sheet, self.t, self.act) = (sheet, t, act)
        _description = State(initialValue: description)
    }

    var body: some View {
        let ready = sheet.inputs != nil && !sheet.saving
        ZStack {
            t.sheetDim.contentShape(Rectangle()).onTapGesture {}
            VStack(spacing: 12) {
                VStack(spacing: 4) {
                    Text("Report a Problem").font(.ui(13, .bold)).foregroundStyle(t.fg).accessibilityAddTraits(.isHeader)
                    Text(ReportSheet.promise)
                        .font(.ui(11)).foregroundStyle(t.fg2).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextField(text: $description, prompt: Text("Describe what happened (optional)").foregroundStyle(t.ladderGray), axis: .vertical) { EmptyView() }
                    .textFieldStyle(.plain).font(.ui(12)).lineLimit(3...3)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .background(t.group, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(t.groupBorder, lineWidth: 0.5))
                    .accessibilityLabel("Describe what happened, optional")
                ScrollView {
                    let preview = sheet.preview(description: description)
                    VStack(alignment: .leading, spacing: 8) {
                        // The issue's title, as GitHub gets it.
                        if let preview {
                            Text(preview.title).font(.ui(11, .semibold)).foregroundStyle(t.fg).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            t.sep.frame(height: 0.5)
                        }
                        Text(preview?.body ?? String(localized: "Reading…"))
                            .font(.key(10)).lineSpacing(1.5).foregroundStyle(t.fg2)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(maxHeight: .infinity)
                .background(t.group, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(t.groupBorder, lineWidth: 0.5))
                .accessibilityLabel("The report")
                if let message = sheet.message {
                    Text(message).font(.ui(11, .medium)).foregroundStyle(t.fg).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // On two rows when the four buttons don't fit on one, as in German and French.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        button(sheet.acted ? "Done" : "Cancel", .cancel, enabled: !sheet.saving)
                        Spacer(minLength: 0)
                        button("Save…", .save, enabled: ready)
                        button("Copy", .copy, enabled: ready)
                        button("Open GitHub Issue", .github, primary: true, enabled: ready)
                    }
                    VStack(alignment: .trailing, spacing: 6) {
                        button("Open GitHub Issue", .github, primary: true, enabled: ready)
                        HStack(spacing: 6) {
                            button(sheet.acted ? "Done" : "Cancel", .cancel, enabled: !sheet.saving)
                            Spacer(minLength: 0)
                            button("Save…", .save, enabled: ready)
                            button("Copy", .copy, enabled: ready)
                        }
                    }
                }
            }
            .padding(EdgeInsets(top: 16, leading: 14, bottom: 14, trailing: 14))
            // Between the tab bar and the footer, which stay in sight around it.
            .frame(width: 388, height: 524)
            .background(t.menuBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
            .shadow(color: t.menuShadow, radius: 16, y: 12)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Report a Problem")
        }
        .accessibilityAddTraits(.isModal)
        .modifier(EscapeKey(active: !sheet.saving) { act(.cancel, description) })
    }

    private func button(_ title: LocalizedStringKey, _ action: ReportAction, primary: Bool = false, enabled: Bool) -> some View {
        Button { act(action, description) } label: {
            Text(title)
                .font(.ui(13, primary ? .semibold : .medium))
                .foregroundStyle(primary ? .white : t.fg)
                .fixedSize()
                .padding(.horizontal, 11)
                .frame(minHeight: 26)
                .background(primary ? t.manualButton : t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}
