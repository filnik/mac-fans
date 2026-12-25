import SwiftUI

enum PanelTab: CaseIterable {
    case overview, energy, battery, history, processes

    static func visible(charger: Charger.State) -> [Self] {
        charger == .absent ? allCases.filter { $0 != .battery } : allCases
    }

    func available(charger: Charger.State) -> Self {
        self == .battery && charger == .absent ? .overview : self
    }

    var title: String {
        switch self {
        case .overview: String(localized: "Overview")
        case .energy: String(localized: "Energy")
        case .battery: String(localized: "Battery")
        case .history: String(localized: "History")
        case .processes: String(localized: "Processes")
        }
    }
}

/// What the panel shows besides the model: the ring files and the processes the daemon reports now.
struct PanelData: Sendable, Equatable {
    var rings = RingData()
    var processes: ProcessSnapshot?
    var powerHistory = PowerHistoryLoad.loading
}

/// What the panel asks the app to do.
@MainActor
struct PanelActions {
    var setProfile: (StatusV2.PowerSource, Profile) -> Void = { _, _ in }
    var setManual: (Int, ManualTimer) -> Void = { _, _ in }
    var backToProfile: () -> Void = {}
    var setKeepAwake: (Bool) -> Void = { _ in }
    var setLidAwake: (Bool) -> Void = { _ in }
    var setLidGuard: (Bool) -> Void = { _ in }
    var setLidTrip: (Int) -> Void = { _ in }
    /// The app's own Keep awake: how long, and its limits.
    var awakeChoose: (KeepAwake.Choice) -> Void = { _ in }
    var awakeSet: (KeepAwake.Setting) -> Void = { _ in }
    /// macOS's energy mode for a power source: 0 Automatic, 1 Low Power, 2 High Power.
    var setEnergyMode: (StatusV2.PowerSource, Int) -> Void = { _, _ in }
    var askQuit: (ProcessEntry, QuitSheet.Kind) -> Void = { _, _ in }
    var answer: (QuitSheet, QuitSheet.Action) -> Void = { _, _ in }
    var donate: (DonationChoice) -> Void = { _ in }
    var service: (ServiceModel.Action) -> Void = { _ in }
    /// "Quiet Fans" (true) or "Not Now" for the call that waits.
    var answerCall: (Bool) -> Void = { _ in }
    /// "Stay Quiet" (true) or "Back to Normal" when the call seems over.
    var answerEnd: (Bool) -> Void = { _ in }
    var endQuiet: () -> Void = {}
    /// The Quiet Fans switch: on quiets the fans, off is End Now.
    var setQuiet: (Bool) -> Void = { _ in }
    var setCalls: (CallSetting) -> Void = { _ in }
    var report: () -> Void = {}
    var answerCrash: (CrashChoice) -> Void = { _ in }
    var reportAction: (ReportAction, String) -> Void = { _, _ in }
    var setCommandScope: (CommandScope) -> Void = { _ in }
    var setRunaway: (GuardSettings.Toggle, Bool) -> Void = { _, _ in }
    var setAutomaticUpdates: (Bool) -> Void = { _ in }
    var setUpdateNotice: (Bool) -> Void = { _ in }
    /// "Notify when the charger isn’t enough".
    var setChargerNotice: (Bool) -> Void = { _ in }
    /// The Battery tab is on screen: fast charger readings and a power history refresh.
    var batteryVisible: (Bool) -> Void = { _ in }
    var retryPowerHistory: () -> Void = {}
    var handledBatteryRequest: () -> Void = {}
    var handledLidRequest: () -> Void = {}
    var checkForUpdates: () -> Void = {}
    var setLanguage: (AppLanguage) -> Void = { _ in }
    var toggleOpenAtLogin: () -> Void = {}
    var openLoginItems: () -> Void = {}
    var refreshLoginItem: () -> Void = {}
}

/// Where each tab starts: the defaults for the app, anything else for the preview renders.
struct PanelPreset {
    var historyRange = HistoryRange.tenMinutes
    var historyHover: Double?
    var processMode = ProcessesView.Mode.now
    var processSort = ProcessSort.power
    var processRange = HistoryRange.hour
    var processHover: Double?
    var selected: ProcessEntry?
    var details: ProcessDetails?
    var hovered: Int32?
    var reportDescription = ""
    /// The hot rule's full note open on the Energy tab.
    var energyInfo = false
    var lidDetails = false
    var batteryRange = HistoryRange.sixHours
    var batteryFocus = false
    var batteryHover: Double?
    /// The Settings tab to show instead of the remembered one.
    var settingsTab: SettingsTab?
}

/// The 420 × 640 panel under the menu bar item. Its size is fixed so switching tabs never resizes it.
struct PanelView: View {
    static let size = CGSize(width: 420, height: 640)

    let model: PanelModel
    let history: History
    var data = PanelData()
    var sheet: QuitSheet?
    /// The 1 € question: it waits while the Quit dialog is open and hides at max cooling.
    var donation = false
    /// A command the daemon refused, shown in the footer for a few seconds.
    var notice: String?
    /// Installing and removing fancurve, when this build has it inside.
    var service = ServiceModel.hidden
    /// The problem report, over everything else.
    var report: ReportSheet?
    var crashOffer = false
    /// The memory guard's switches, in Settings.
    var runaway = GuardSettings()
    var language = LanguageSetting()
    var updates = UpdateSettings()
    var loginItem = LoginItemStatus.on
    /// An external charger shortcut asks for the Battery tab.
    var batteryRequests = 0
    var lidRequests = 0
    var actions = PanelActions()
    var preset = PanelPreset()
    @State var tab = PanelTab.overview
    @State var settings = false
    @State private var lidDetails = false
    @AppStorage(SettingsTab.storageKey) private var storedSettingsTab = SettingsTab.general.rawValue
    @Environment(\.colorScheme) private var scheme

    private var activeTab: PanelTab { tab.available(charger: model.charger.state) }

    private var settingsTab: SettingsTab { preset.settingsTab ?? SettingsTab(stored: storedSettingsTab) }

    private func openSettings(_ entry: SettingsEntry) {
        storedSettingsTab = entry.tab(remembered: settingsTab).rawValue
        settings = true
    }

    var body: some View {
        let t = Theme.of(scheme)
        let asking = donation && !crashOffer && sheet == nil && report == nil && model.menu.tone != .red
        let dialog = sheet != nil || crashOffer || asking || report != nil
        VStack(spacing: 0) {
            if settings {
                settingsBar(t)
                // Under a dialog ⌘1…⌘4 would switch the tab hidden behind it.
                SettingsTabBar(selected: settingsTab, t: t, shortcuts: !asking && !crashOffer && report == nil) {
                    storedSettingsTab = $0.rawValue
                }
                    .padding(EdgeInsets(top: 8, leading: 12, bottom: 0, trailing: 12))
            } else {
                tabs(t).padding(EdgeInsets(top: 12, leading: 12, bottom: 0, trailing: 12))
            }
            Group {
                if settings {
                    // Its notes grow with what went wrong: past the panel's height it scrolls, the scroller in the margin.
                    ScrollView {
                        SettingsView(
                            model: model.settings, service: service, runaway: runaway, language: language, updates: updates, loginItem: loginItem,
                            tab: settingsTab, t: t,
                            actions: actions)
                            .padding(.horizontal, 16).padding(.bottom, 16)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .padding(.horizontal, -16)
                    .id(settingsTab)
                } else {
                    switch activeTab {
                    case .overview:
                        OverviewView(model: model, t: t, actions: actions, report: model.card.report && !service.needsSetup,
                            openSettings: { openSettings(.profileMenu) }, openTab: {
                                lidDetails = false
                                tab = $0
                            })
                    case .energy:
                        // A caption or an error can make it longer than the panel: it scrolls, the scroller in the margin.
                        ScrollView {
                            Group {
                                if (lidDetails || preset.lidDetails) && model.hasLid {
                                    LidView(model: model, t: t, actions: actions, back: { lidDetails = false })
                                } else {
                                    EnergyView(model: model, t: t, actions: actions, infoOpen: preset.energyInfo,
                                               openLid: { lidDetails = true })
                                }
                            }
                            .padding(.horizontal, 16).padding(.bottom, 16)
                        }
                        .id(lidDetails || preset.lidDetails)
                        .scrollBounceBehavior(.basedOnSize)
                        .padding(.horizontal, -16)
                    case .battery:
                        ScrollView {
                            BatteryView(snapshot: model.charger, history: data.powerHistory, now: model.now, t: t,
                                        events: data.rings.events, range: preset.batteryRange, batteryFocus: preset.batteryFocus,
                                        hover: preset.batteryHover, retry: actions.retryPowerHistory)
                                .padding(.horizontal, 16).padding(.bottom, 16)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .padding(.horizontal, -16)
                        .scrollIndicators(.hidden)
                        .onAppear { actions.batteryVisible(true) }
                        .onDisappear { actions.batteryVisible(false) }
                    case .history:
                        HistoryView(
                            model: model, history: history, rings: data.rings, t: t, range: preset.historyRange,
                            hover: preset.historyHover)
                    case .processes:
                        ProcessesView(
                            model: model, data: data, t: t, actions: actions, preset: preset, dialog: dialog)
                    }
                }
            }
            .padding(EdgeInsets(top: 16, leading: 16, bottom: 0, trailing: 16))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Under a dialog ⌘, would open Settings behind it.
            footer(t, settingsKey: !dialog)
        }
        // Under the panel's tabs, or under Settings' tab bar, which it would hide while the call waits for an answer.
        .overlay(alignment: .top) {
            if let call = model.call { CallBanner(card: call, t: t, answer: call.endsIn == nil ? actions.answerCall : actions.answerEnd).padding(.top, settings ? 122 : 48) }
        }
        .onChange(of: batteryRequests, initial: true) { _, requests in
            guard requests > 0 else { return }
            settings = false
            tab = PanelTab.battery.available(charger: model.charger.state)
            actions.handledBatteryRequest()
        }
        .onChange(of: lidRequests, initial: true) { _, requests in
            guard requests > 0 else { return }
            settings = false
            lidDetails = true
            tab = .energy
            actions.handledLidRequest()
        }
        .onChange(of: model.charger.state) { _, state in
            tab = tab.available(charger: state)
        }
        // A failed Install, Remove, Update or Repair explains itself on the About tab: show it, wherever the user went.
        .onChange(of: service.report) { _, failed in
            if failed, settings { storedSettingsTab = SettingsTab.about.rawValue }
        }
        .overlay { if let sheet, tab == .processes, !settings { QuitDialog(sheet: sheet, t: t, actions: actions) } }
        .overlay { if asking { DonationDialog(t: t, answer: actions.donate) } }
        .overlay { if crashOffer { CrashDialog(t: t, answer: actions.answerCrash) } }
        .overlay { if let report { ReportDialog(sheet: report, t: t, description: preset.reportDescription, act: actions.reportAction) } }
        .environment(\.openURL, OpenURLAction { url in
            guard url == ReportLink.url else { return .systemAction }
            actions.report()
            return .handled
        })
        .frame(width: Self.size.width, height: Self.size.height)
        .background(t.panel)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
    }

    private func tabs(_ t: Theme) -> some View {
        let visible = PanelTab.visible(charger: model.charger.state)
        return SegmentedBar(
            items: visible.map(\.title), selected: visible.firstIndex(of: activeTab) ?? 0, t: t,
            height: 28, fontSize: 13, radius: 9
        ) { tab = visible[$0] }
    }

    private func settingsBar(_ t: Theme) -> some View {
        ZStack {
            Text("Settings").font(.ui(13, .semibold)).foregroundStyle(t.fg)
            HStack {
                Button { settings = false } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).frame(width: 16, height: 16)
                        Text("Back").font(.ui(13, .medium))
                    }
                    .foregroundStyle(t.fg)
                    .padding(.leading, 4).padding(.trailing, 10)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
            }
        }
        .frame(height: 28)
        .padding(EdgeInsets(top: 12, leading: 12, bottom: 0, trailing: 12))
    }

    private func footer(_ t: Theme, settingsKey: Bool) -> some View {
        VStack(spacing: 0) {
            t.sep.frame(height: 0.5)
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    Circle().fill(model.footerIsWarning || notice != nil ? t.amber : t.green).frame(width: 7, height: 7)
                    // Registered and waiting for macOS: the button goes straight to Login Items & Extensions.
                    let approve = service.busy ? nil : service.buttons.first { $0.action == .openLoginItems }
                    Text(notice ?? (approve != nil ? service.title : model.footer)).font(.ui(11)).foregroundStyle(t.fg2).monospacedDigit().lineLimit(2)
                    if let approve {
                        Button { actions.service(.openLoginItems) } label: {
                            Text(approve.title).font(.ui(11, .medium)).foregroundStyle(t.fg).fixedSize()
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(t.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if service.needsSetup, !(settings && settingsTab == .about) {
                        Button { openSettings(.serviceSetup) } label: {
                            Text("Set up…").font(.ui(11, .medium)).foregroundStyle(t.fg)
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(t.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Set up the fan service")
                    }
                }
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Button { if settings { settings = false } else { openSettings(.gear) } } label: {
                        Image(systemName: "gearshape").font(.system(size: 14, weight: .regular)).foregroundStyle(t.fg)
                            .frame(width: 28, height: 28)
                            .background(settings ? t.segTrack : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(settingsKey ? KeyboardShortcut(",") : nil)
                    .accessibilityLabel("Settings")
                    .accessibilityAddTraits(settings ? .isSelected : [])
                    Button { NSApplication.shared.terminate(nil) } label: {
                        HStack(spacing: 8) {
                            Text("Quit").font(.ui(13, .medium)).foregroundStyle(t.fg)
                            Text(verbatim: "⌘Q").font(.ui(13)).foregroundStyle(t.fg2)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(t.control, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("q")
                }
            }
            .padding(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 12))
        }
    }
}

/// The segmented control the design draws by hand: the tabs, the ranges, Now / Over time.
/// Every label keeps its padding whichever segment is selected; the segments fill the bar.
struct SegmentedBar: View {
    let items: [String]
    let selected: Int
    let t: Theme
    var height = 24.0
    var fontSize = 11.0
    var radius = 8.0
    let pick: (Int) -> Void

    var body: some View {
        SegmentLayout {
            ForEach(items.indices, id: \.self) { index in
                let on = index == selected
                Button { pick(index) } label: {
                    ZStack {
                        // The wider weight always takes its room, so selecting a segment moves nothing.
                        Text(items[index]).font(.ui(fontSize, .semibold)).hidden()
                        Text(items[index]).font(.ui(fontSize, on ? .semibold : .medium)).foregroundStyle(t.fg)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: height - 4, maxHeight: height - 4)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: radius - 2, style: .continuous)
                                .fill(t.segSel)
                                .shadow(color: t.segShadow, radius: 1, y: 1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(t.segTrack, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Segments of equal width, except that a label too long for its share gets the room it needs from the others.
struct SegmentLayout: Layout {
    static let spacing = 2.0
    /// On each side of a label. Where not every label can have it, all get the same smaller one.
    static let padding = 10.0

    /// The segments' widths, which add up to `total`, for labels this wide.
    static func widths(labels: [Double], total: Double) -> [Double] {
        guard !labels.isEmpty else { return [] }
        let share = min(2 * padding, (total - labels.reduce(0, +)) / Double(labels.count))
        let needed = labels.map { $0 + share }
        var rest = total, open = needed.count
        for width in needed.sorted(by: >) where width * Double(open) > rest {
            rest -= width
            open -= 1
        }
        let level = open > 0 ? rest / Double(open) : 0
        return needed.map { max($0, level) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let labels = subviews.map { $0.sizeThatFits(.unspecified) }
        let ideal = labels.reduce(0) { $0 + $1.width + 2 * Self.padding } + Self.spacing * Double(max(0, labels.count - 1))
        return CGSize(width: proposal.width ?? ideal, height: labels.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let labels = subviews.map { Double($0.sizeThatFits(.unspecified).width) }
        let widths = Self.widths(labels: labels, total: bounds.width - Self.spacing * Double(max(0, labels.count - 1)))
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths) {
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: max(0, width), height: bounds.height))
            x += width + Self.spacing
        }
    }
}

/// The pill that opens a profile menu, in Overview and in Settings.
struct ProfileMenu: View {
    let selected: Profile
    let t: Theme
    var paused = false
    var disabled = false
    /// "Settings…" at the bottom, with what the other power source uses.
    var settings: (detail: String?, open: () -> Void)?
    let pick: (Profile) -> Void

    var body: some View {
        Menu {
            Section("Apple runs the fans") { item(.apple) }
            Section("fancurve runs the fans") { ForEach(Profile.fancurveRun, id: \.self) { item($0) } }
            if let settings {
                Divider()
                Button { settings.open() } label: {
                    Text("Settings…")
                    if let detail = settings.detail { Text(detail) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(paused ? .clear : selected.curve == nil ? t.ladderGray : t.orange)
                    .overlay { if paused { Circle().strokeBorder(t.fg3, lineWidth: 1.5) } }
                    .frame(width: 7, height: 7)
                Text(selected.name).font(.ui(12, .medium))
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
            }
            .foregroundStyle(disabled ? t.fg3 : t.fg)
            .padding(.leading, 9).padding(.trailing, 6)
            .frame(height: 24)
            .background(t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .disabled(disabled)
        .accessibilityLabel("Profile: \(selected.name)")
    }

    private func item(_ profile: Profile) -> some View {
        Toggle(isOn: Binding(get: { profile == selected }, set: { _ in pick(profile) })) {
            Text(profile.name)
            Text(profile.line)
        }
    }
}

/// Quit, Force Quit or keep waiting: the dialog over the Processes tab.
struct QuitDialog: View {
    let sheet: QuitSheet
    let t: Theme
    let actions: PanelActions

    var body: some View {
        ZStack {
            t.sheetDim.contentShape(Rectangle()).onTapGesture {}
            VStack(spacing: 10) {
                ProcessIcon(process: sheet.process, size: 40, t: t)
                Text(sheet.title).font(.ui(13, .bold)).foregroundStyle(t.fg).multilineTextAlignment(.center)
                Text(sheet.message).font(.ui(11)).lineSpacing(2).foregroundStyle(t.fg2).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 6) {
                    ForEach(sheet.buttons, id: \.title) { button in
                        Button { actions.answer(sheet, button.action) } label: {
                            Text(button.title)
                                .font(.ui(13, button.style == .primary ? .semibold : .medium))
                                .foregroundStyle(button.style == .primary ? .white : button.style == .destructive ? t.redText : t.fg)
                                .frame(maxWidth: .infinity, minHeight: 26)
                                .background(
                                    button.style == .primary ? t.manualButton : t.control,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
            .padding(EdgeInsets(top: 18, leading: 16, bottom: 14, trailing: 16))
            .frame(width: 260)
            .background(t.menuBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
            .shadow(color: t.menuShadow, radius: 16, y: 12)
        }
        .accessibilityAddTraits(.isModal)
    }
}
