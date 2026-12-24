import AppKit
import SwiftUI

enum ProcessSort: CaseIterable {
    case power, cpu, memory

    var title: String {
        switch self {
        case .power: String(localized: "Power", comment: "Column: watts")
        case .cpu: "CPU"
        case .memory: String(localized: "Memory")
        }
    }

    func value(_ process: ProcessEntry) -> Double {
        switch self {
        case .power: process.watts
        case .cpu: process.cpu
        case .memory: process.memory
        }
    }
}

/// What uses the power: a task-manager list of now, and stacked power by process over time.
struct ProcessesView: View {
    enum Mode: CaseIterable {
        case now, time

        var title: String {
            self == .now ? String(localized: "Now", comment: "The present moment") : String(localized: "Over time")
        }
    }

    let model: PanelModel
    let data: PanelData
    let t: Theme
    let actions: PanelActions
    /// The Quit dialog is open: Esc is left to the panel.
    let dialog: Bool
    @State private var mode: Mode
    @State private var sort: ProcessSort
    @State private var range: HistoryRange
    @State private var hover: HoverState
    /// The process as it was when its row was selected: the pane keeps it after it leaves the list.
    @State private var selected: ProcessEntry?
    @State private var details: ProcessDetails?
    @State private var hovered: Int32?

    init(
        model: PanelModel, data: PanelData, t: Theme, actions: PanelActions, preset: PanelPreset = PanelPreset(), dialog: Bool = false
    ) {
        (self.model, self.data, self.t, self.actions, self.dialog) = (model, data, t, actions, dialog)
        _mode = State(initialValue: preset.processMode)
        _sort = State(initialValue: preset.processSort)
        _range = State(initialValue: preset.processRange)
        _hover = State(initialValue: HoverState(preset.processHover))
        _selected = State(initialValue: preset.selected)
        _details = State(initialValue: preset.details)
        _hovered = State(initialValue: preset.hovered)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                SegmentedBar(items: Mode.allCases.map(\.title), selected: mode == .now ? 0 : 1, t: t, fontSize: 12) {
                    mode = Mode.allCases[$0]
                    hover.fraction = nil
                }
                .frame(width: 176)
                Spacer(minLength: 0)
                if mode == .now, let snapshot = data.processes, !snapshot.isMeasuring {
                    Text("All processes: \(Format.watts(snapshot.totalWatts))").font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2)
                }
            }
            .frame(height: 24)
            .padding(.bottom, 12)
            if mode == .now { now } else { ProcessTimeView(model: model, rings: data.rings, t: t, range: $range, hover: hover) }
        }
    }

    // MARK: Now

    private let columns: [CGFloat] = [66, 46, 62]

    /// A pid can be reused once its process has gone: the selection also needs the same owner and name.
    private func isSelected(_ process: ProcessEntry) -> Bool {
        guard let selected else { return false }
        return selected.pid == process.pid && selected.uid == process.uid && selected.name == process.name
    }

    private func select(_ process: ProcessEntry?) {
        selected = process
        details = process.map { ProcessDetails.of($0) }
    }

    private var now: some View {
        let list = (data.processes?.processes ?? []).sorted { sort.value($0) > sort.value($1) }
        let top = list.map(sort.value).max() ?? 0
        let current = list.first { isSelected($0) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Process").frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Array(ProcessSort.allCases.enumerated()), id: \.element) { index, column in
                    Button { sort = column } label: {
                        HStack(spacing: 2) {
                            Text(column.title).fontWeight(column == sort ? .semibold : .regular)
                            Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).opacity(column == sort ? 1 : 0)
                        }
                        .foregroundStyle(column == sort ? t.fg : t.fg2)
                        .frame(width: columns[index], height: 18, alignment: .trailing)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(column == sort ? .isSelected : [])
                }
            }
            .font(.ui(11)).foregroundStyle(t.fg2)
            .padding(.horizontal, 8)
            .padding(.bottom, 5)
            t.sep.frame(height: 0.5)
            if list.isEmpty {
                Text(data.processes?.isMeasuring == true ? String(localized: "Measuring…") : model.link.reason ?? "").font(.ui(12)).foregroundStyle(t.fg2).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.pid) { index, process in row(process, index: index, top: top) }
                        }
                        .padding(.vertical, 4)
                    }
                    .padding(.horizontal, -8)
                    // The pane takes room from the bottom of the list: keep the row just tapped in sight.
                    .onChange(of: selected?.pid) { _, pid in if let pid { scroller.scrollTo(pid) } }
                }
            }
            if let selected {
                t.sep.frame(height: 0.5)
                pane(current ?? selected, gone: current == nil)
            }
        }
        .modifier(EscapeKey(active: selected != nil && !dialog) { select(nil) })
    }

    private func row(_ process: ProcessEntry, index: Int, top: Double) -> some View {
        let own = ProcessQuit.canQuit(uid: process.uid, pid: process.pid)
        let isSelected = isSelected(process), active = isSelected || process.pid == hovered
        let caption = !own && active ? String(localized: "System process") : process.caption
        return HStack(spacing: 8) {
            ProcessIcon(process: process, size: 20, t: t)
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(process.name).font(.ui(13)).foregroundStyle(t.fg)
                    if !caption.isEmpty { Text(caption).font(.ui(11)).foregroundStyle(!own && active ? t.fg : t.fg2) }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { actions.askQuit(process, .confirm) } label: {
                    Image(systemName: "xmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(own ? t.fg : t.fg3)
                        .frame(width: 20, height: 20).background(t.control, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!own)
                .opacity(active ? (own ? 1 : 0.4) : 0)
                .help(own ? String(localized: "Quit \(process.label)…") : String(localized: "System process: only macOS can stop it"))
                .accessibilityLabel(own ? String(localized: "Quit \(process.label)") : String(localized: "\(process.label) is a system process and can’t be quit"))
            }
            cell(Format.watts(process.watts), .power, process, top).frame(width: columns[0], alignment: .trailing)
            cell(Format.cpu(process.cpu), .cpu, process, top).frame(width: columns[1], alignment: .trailing)
            cell(Format.memory(bytes: process.memory), .memory, process, top).frame(width: columns[2], alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 32)
        .background(
            isSelected ? t.menuHi : process.pid == hovered ? t.control : index % 2 == 1 ? t.zebra : .clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { select(isSelected ? nil : process) }
        .onHover { inside in
            if inside { hovered = process.pid } else if hovered == process.pid { hovered = nil }
        }
        .contextMenu {
            Button("Quit \(process.label)…") { actions.askQuit(process, .confirm) }.disabled(!own)
            Button("Force Quit \(process.label)…") { actions.askQuit(process, .force) }.disabled(!own)
            if !own {
                Divider()
                Text("System process: only macOS can stop it.")
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The value, and under the sorted column a bar of its share of the largest.
    private func cell(_ text: String, _ column: ProcessSort, _ process: ProcessEntry, _ top: Double) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(text).font(.ui(12, column == sort ? .semibold : .regular)).monospacedDigit().foregroundStyle(t.fg).fixedSize()
            Capsule().fill(t.barGray)
                .frame(width: column == sort && top > 0 ? max(2, column.value(process) / top * 40) : 0, height: 2)
        }
    }

    // MARK: Details

    /// The selected process in place of the footnote: only the lines there is something for.
    private func pane(_ process: ProcessEntry, gone: Bool) -> some View {
        let own = ProcessQuit.canQuit(uid: process.uid, pid: process.pid)
        let caption = process.caption, path = process.path ?? ""
        let arguments = (details?.arguments ?? []).joined(separator: " ")
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 10) {
                ProcessIcon(process: process, size: 28, t: t)
                VStack(alignment: .leading, spacing: 1) {
                    Text(process.name).font(.ui(13, .semibold)).foregroundStyle(t.fg).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    if !caption.isEmpty { Text(caption).font(.ui(11)).foregroundStyle(t.fg2).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                HStack(spacing: 6) {
                    if !path.isEmpty {
                        paneButton("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: process.isApp ? process.bundlePath ?? path : path)])
                        }
                    }
                    paneButton("Quit…", enabled: own) { actions.askQuit(process, .confirm) }
                        .help(own ? String(localized: "Quit \(process.label)…") : String(localized: "System process: only macOS can stop it"))
                }
                .padding(.top, 2)
            }
            .padding(.bottom, 2)
            Text(summary(process, gone: gone)).font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if !path.isEmpty { field("Path", path, lines: 1) }
            if !arguments.isEmpty { field("Command", arguments, lines: 2) }
            if let app = details?.app {
                field("App", [app.name, app.version, app.identifier].compactMap(\.self).joined(separator: " · "), lines: 1)
            }
            if gone { Text("Not in the list any more").font(.ui(11)).foregroundStyle(t.fg3) }
        }
        .padding(.top, 10).padding(.bottom, 12)
    }

    /// "PID 812 · filippo · running for 3 h 12 min · started by launchd"
    private func summary(_ process: ProcessEntry, gone: Bool) -> String {
        var parts = ["PID \(process.pid)"] + [details?.user].compactMap(\.self)
        let parent = details?.parentName
        if let started = details?.started {
            // Off the list it may have ended: its start time stays true, a running time would not.
            let day = Calendar.current.isDate(started, inSameDayAs: model.now)
            let at = day ? Format.time(started) : Format.dayTime(started)
            if gone {
                parts.append(parent.map { String(localized: "started at \(at) by \($0)") } ?? String(localized: "started at \(at)"))
            } else {
                parts += [Format.runningFor(model.now.timeIntervalSince(started))] + [parent.map { String(localized: "started by \($0)") }].compactMap(\.self)
            }
        }
        return parts.joined(separator: " · ")
    }

    private func field(_ label: LocalizedStringKey, _ value: String, lines: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(t.fg2).frame(width: 66, alignment: .leading)
            Text(value).foregroundStyle(t.fg).lineLimit(lines).truncationMode(lines == 1 ? .middle : .tail)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled).help(value)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.ui(11))
    }

    private func paneButton(_ title: LocalizedStringKey, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.ui(12, .medium)).foregroundStyle(enabled ? t.fg : t.fg3)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .fixedSize()
    }
}

/// Esc runs `action` instead of reaching the panel, which would close, while `active`.
struct EscapeKey: ViewModifier {
    let active: Bool
    let action: () -> Void
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, active in watch(active) }
            .onDisappear { watch(false) }
    }

    private func watch(_ on: Bool) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = on ? NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [action] event in
            guard event.keyCode == 53 else { return event }
            action()
            return nil
        } : nil
    }
}

/// The app's real icon when its bundle is on disk and can be opened without macOS asking the user; otherwise the
/// design's tiles: a letter for apps, a prompt for tools.
struct ProcessIcon: View {
    let process: ProcessEntry
    let size: CGFloat
    let t: Theme

    private final class Cached {
        /// nil for a bundle that is not to be opened.
        let image: NSImage?
        init(_ image: NSImage?) { self.image = image }
    }

    /// Bounded: bundle paths keep changing over weeks (translocated apps, fresh builds).
    @MainActor private static let cache = {
        let cache = NSCache<NSString, Cached>()
        cache.countLimit = 64
        return cache
    }()

    /// NSRunningApplication's icon is no way around `canRead`: it opens the bundle's PkgInfo from this process too.
    @MainActor static func icon(
        of process: ProcessEntry, canRead: (String) -> Bool = { PrivatePlaces.canRead($0) }, read: (String) -> NSImage? = onDisk
    ) -> NSImage? {
        guard process.isApp, let bundle = process.bundlePath else { return nil }
        if let cached = cache.object(forKey: bundle as NSString) { return cached.image }
        let allowed = canRead(bundle), image = allowed ? read(bundle) : nil
        if image != nil || !allowed { cache.setObject(Cached(image), forKey: bundle as NSString) }
        return image
    }

    nonisolated private static func onDisk(_ bundle: String) -> NSImage? {
        FileManager.default.fileExists(atPath: bundle) ? NSWorkspace.shared.icon(forFile: bundle) : nil
    }

    var body: some View {
        Group {
            if let icon = Self.icon(of: process) {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else if process.isApp {
                Text(process.name.prefix(1).uppercased()).font(.ui(size * 0.55, .semibold)).foregroundStyle(t.tileFg)
                    .frame(width: size, height: size)
                    .background(t.tile, in: RoundedRectangle(cornerRadius: size / 4, style: .continuous))
            } else {
                Text(verbatim: ">_").font(.key(size * 0.42, .bold)).foregroundStyle(t.execFg)
                    .frame(width: size, height: size)
                    .background(t.exec, in: RoundedRectangle(cornerRadius: size / 4, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: size / 4, style: .continuous).strokeBorder(t.sep, lineWidth: 0.5))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Stacked power by process, with the chip temperature as a strip above the bars and the totals in a table.
struct ProcessTimeView: View {
    let model: PanelModel
    let rings: RingData
    let t: Theme
    @Binding var range: HistoryRange
    let hover: HoverState
    @State private var cache = SeriesCache<ProcessKey, ProcessSeries>()

    private let width = PanelView.size.width - 32, plotX = 34.0, plotWidth = PanelView.size.width - 96
    private let plotTop = 80.0, plotHeight = 140.0

    private func bin(at fraction: Double?, _ series: ProcessSeries) -> ProcessBin? {
        fraction.flatMap { fraction in series.bins.first { series.fraction($0.from) <= fraction && fraction < series.fraction($0.to) } }
    }

    var body: some View {
        let series = cache.value(for: ProcessKey(range: range, rings: rings)) {
            ProcessSeries.make(range: range, now: model.now, rings: rings)
        }
        let scale = series.scale
        ZStack(alignment: .topLeading) {
            SegmentedBar(
                items: HistoryRange.allCases.map(\.label), selected: HistoryRange.allCases.firstIndex(of: range) ?? 0, t: t
            ) {
                range = HistoryRange.allCases[$0]
                hover.fraction = nil
            }
            .frame(width: width)
            HStack {
                Text("Power by process, \(range.title)").font(.ui(12, .semibold)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                if series.hasData { Text("Total \(Format.energy(series.totalWh))").font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2) }
            }
            .frame(width: width, height: 18).offset(y: 34)
            sleeps(series)
            HoverReader(hover) { fraction in
                if let bin = bin(at: fraction, series) {
                    RoundedRectangle(cornerRadius: 4).fill(t.control)
                        .frame(width: max(2, x(bin.to, series) - x(bin.from, series)), height: 168)
                        .offset(x: plotX + x(bin.from, series), y: 56)
                }
            }
            ribbon(series)
            bars(series, scale)
            AxisLabels(labels: series.axis, t: t) { plotX + x($0, series) }.offset(y: 226)
            legend.offset(y: 248)
            table(series).offset(y: 272)
            if !series.hasData {
                Text("No history for this range yet").font(.ui(11)).foregroundStyle(t.fg2)
                    .frame(width: plotWidth, height: plotHeight).offset(x: plotX, y: plotTop)
            }
            Color.clear.contentShape(Rectangle())
                .frame(width: plotWidth, height: 168)
                .onContinuousHover { hover.move($0, width: plotWidth) }
                .offset(x: plotX, y: 56)
            HoverReader(hover) { fraction in
                if let bin = bin(at: fraction, series) {
                    let middle = (x(bin.from, series) + x(bin.to, series)) / 2
                    Tooltip(title: title(bin), rows: rows(bin, series), t: t)
                        .offset(x: middle > plotWidth / 2 ? plotX + x(bin.from, series) - 10 - 172 : plotX + x(bin.to, series) + 10, y: 84)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(width: width, height: 472, alignment: .topLeading)
    }

    private func x(_ date: Date, _ series: ProcessSeries) -> Double { series.fraction(date) * plotWidth }
    private func color(_ slot: Int?) -> Color { slot.map { t.process[$0 % t.process.count] } ?? t.processOther }

    private func sleeps(_ series: ProcessSeries) -> some View {
        ForEach(series.sleeps.indices, id: \.self) { index in
            let span = series.sleeps[index]
            let width = max(1, x(span.to, series) - x(span.from, series))
            t.sleep.frame(width: width, height: 160)
                .overlay(alignment: .bottom) {
                    if width >= 12 { Image(systemName: "moon.fill").font(.system(size: 8)).foregroundStyle(t.sleepIcon).padding(.bottom, 6) }
                }
                .offset(x: plotX + x(span.from, series), y: 60)
        }
    }

    @ViewBuilder private func ribbon(_ series: ProcessSeries) -> some View {
        Text("Chip").font(.ui(10)).foregroundStyle(t.fg2).frame(width: 28, height: 12, alignment: .trailing).offset(y: 60)
        ZStack(alignment: .topLeading) {
            t.track
            ForEach(series.bins.indices, id: \.self) { index in
                if series.bins[index].hasData, let temperature = series.bins[index].temperature {
                    t.heat(temperature)
                        .frame(width: max(0.5, x(series.bins[index].to, series) - x(series.bins[index].from, series)))
                        .offset(x: x(series.bins[index].from, series))
                }
            }
        }
        .frame(width: plotWidth, height: 12, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .offset(x: plotX, y: 60)
    }

    /// One path per colour: each bar stacks its slots from the bottom, 2 pt apart, the top one rounded.
    private func stack(_ series: ProcessSeries, _ top: Double) -> [Path] {
        var paths = [Path](repeating: Path(), count: series.slots.count + 1)
        let unit = plotHeight / top
        for bin in series.bins where bin.hasData {
            let left = x(bin.from, series), right = x(bin.to, series)
            let width = min(24, right - left - 2)
            guard width >= 0.8 else { continue }
            let origin = (left + right) / 2 - width / 2
            let last = bin.watts.lastIndex { $0 * unit >= 1 }
            var sum = 0.0, first = true
            for (slot, watts) in bin.watts.enumerated() {
                let upper = plotHeight - (sum + watts) * unit, lower = plotHeight - sum * unit - (first ? 0 : 2)
                sum += watts
                guard watts * unit >= 1 else { continue }
                first = false
                guard lower - upper >= 0.5 else { continue }
                let radius = slot == last ? min(2, width / 2, lower - upper) : 0
                paths[slot].addPath(UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
                    .path(in: CGRect(x: origin, y: upper, width: width, height: lower - upper)))
            }
        }
        return paths
    }

    @ViewBuilder private func bars(_ series: ProcessSeries, _ scale: (top: Double, step: Double)) -> some View {
        let lines = Array(stride(from: scale.step, through: scale.top, by: scale.step))
        let paths = stack(series, scale.top)
        ZStack(alignment: .topLeading) {
            Path { path in
                for value in lines {
                    path.move(to: CGPoint(x: 0, y: plotHeight * (1 - value / scale.top)))
                    path.addLine(to: CGPoint(x: plotWidth, y: plotHeight * (1 - value / scale.top)))
                }
                for date in series.midnights {
                    path.move(to: CGPoint(x: x(date, series), y: 0))
                    path.addLine(to: CGPoint(x: x(date, series), y: plotHeight))
                }
            }
            .stroke(t.grid, lineWidth: 1)
            Path { $0.move(to: CGPoint(x: 0, y: plotHeight)); $0.addLine(to: CGPoint(x: plotWidth, y: plotHeight)) }.stroke(t.base, lineWidth: 1)
            ForEach(paths.indices, id: \.self) { slot in paths[slot].fill(color(slot < series.slots.count ? slot : nil)) }
        }
        .frame(width: plotWidth, height: plotHeight, alignment: .topLeading)
        .offset(x: plotX, y: plotTop)
        .accessibilityHidden(true)
        ForEach([0] + lines, id: \.self) { value in
            Text(verbatim: value == scale.top ? "\(Int(value)) W" : "\(Int(value))").font(.ui(10)).monospacedDigit().foregroundStyle(t.fg3).fixedSize()
                .frame(height: 12).offset(x: plotX + plotWidth + 6, y: plotTop + plotHeight * (1 - value / scale.top) - 6)
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Text("Chip °C").fixedSize()
                Text(verbatim: "55").monospacedDigit()
                LinearGradient(colors: [55, 64, 72, 80, 86, 92, 100].map(t.heat), startPoint: .leading, endPoint: .trailing)
                    .frame(width: 56, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                Text(verbatim: "100").monospacedDigit()
            }
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(t.sleep).overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(t.sep, lineWidth: 0.5))
                    .frame(width: 10, height: 10)
                Text("Asleep")
            }
        }
        .font(.ui(11)).foregroundStyle(t.fg2).frame(height: 14)
    }

    private func table(_ series: ProcessSeries) -> some View {
        VStack(spacing: 0) {
            columns {
                Text("Process")
            } energy: {
                Text("Energy")
            } peak: {
                Text("Peak")
            } onTop: {
                Text("On top")
            }
            .font(.ui(11)).foregroundStyle(t.fg2)
            .padding(.bottom, 4)
            t.sep.frame(height: 0.5)
            ForEach(Array(series.table.enumerated()), id: \.offset) { index, row in
                columns {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(color(row.slot)).frame(width: 10, height: 10)
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(row.name).foregroundStyle(t.fg).truncationMode(.middle)
                            if !row.hint.isEmpty { Text(row.hint).font(.ui(11)).foregroundStyle(t.fg2).fixedSize() }
                        }
                        .lineLimit(1)
                    }
                } energy: {
                    Text(row.energy).fontWeight(.semibold)
                } peak: {
                    Text(row.peak)
                } onTop: {
                    Text(row.onTop)
                }
                .font(.ui(12)).monospacedDigit().foregroundStyle(t.fg)
                .frame(height: 25)
                .background(index % 2 == 1 ? t.zebra : .clear, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: width)
    }

    private func columns(
        @ViewBuilder name: () -> some View, @ViewBuilder energy: () -> some View, @ViewBuilder peak: () -> some View,
        @ViewBuilder onTop: () -> some View
    ) -> some View {
        HStack(spacing: 8) {
            name().frame(maxWidth: .infinity, alignment: .leading)
            energy().fixedSize().frame(width: 54, alignment: .trailing)
            peak().fixedSize().frame(width: 46, alignment: .trailing)
            onTop().fixedSize().frame(width: 50, alignment: .trailing)
        }
        .padding(.horizontal, 8)
    }

    private func title(_ bin: ProcessBin) -> String {
        let span = Format.time(bin.from) + "–" + Format.time(bin.to)
        switch range {
        case .week: return Format.day(bin.from) + ", " + span
        case .day: return Format.weekday(bin.from) + " " + span
        default: return span
        }
    }

    private func rows(_ bin: ProcessBin, _ series: ProcessSeries) -> [(String, String, Color)] {
        guard bin.hasData else {
            let middle = bin.from.addingTimeInterval(bin.to.timeIntervalSince(bin.from) / 2)
            let sleep = series.sleeps.first { $0.contains(middle) }
            return [(sleep == nil ? String(localized: "No data") : String(localized: "Asleep"),
                     sleep.map { Format.time($0.from) + "–" + Format.time($0.to) } ?? "", t.fg3)]
        }
        var rows: [(String, String, Color)] = []
        if let temperature = bin.temperature {
            rows.append((String(localized: "Chip"), Format.temperature(temperature) + " °C", t.heat(temperature)))
        }
        if bin.maxCooling { rows.append((String(localized: "Fans"), String(localized: "Max cooling"), t.red)) }
        let named = series.slots.indices.filter { series.slots[$0] != nil && bin.watts[$0] >= 0.05 }.sorted { bin.watts[$0] > bin.watts[$1] }
        for slot in named { rows.append((series.slots[slot]?.short ?? "", Format.watts(bin.watts[slot]), color(slot))) }
        rows.append((String(localized: "Other", comment: "Every process not shown by name"), Format.watts(bin.watts[series.slots.count]), color(nil)))
        rows.append((String(localized: "All", comment: "Every process together"), Format.watts(bin.total), .clear))
        return rows
    }
}
