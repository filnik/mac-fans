import AppKit
import SwiftUI

struct OverviewView: View {
    let model: PanelModel
    let t: Theme
    var actions = PanelActions()
    /// "Report…" after the card's text.
    var report = false
    /// Set by the layout tests, which measure one step alone; nil takes the first that fits.
    var step: Step?
    var openSettings: () -> Void = {}
    /// Status lines can open Battery or Energy.
    var openTab: (PanelTab) -> Void = { _ in }
    /// The slider's value while the pointer holds it, and until fancurve confirms it.
    @State private var pending: Int?
    @Environment(\.displayScale) private var scale
    /// Quiet Fans as last switched, until the model shows it.
    @State private var pendingQuiet: Bool?

    /// The layout from the roomiest to the last resort: closer together with up to two fans, then the fan rows scroll.
    enum Step { case regular, compact, scrolling }

    var body: some View {
        // A taller state or a longer translation can leave less room than the panel has.
        if let step {
            layout(step)
        } else {
            ViewThatFits(in: .vertical) {
                layout(.regular)
                layout(.compact)
                layout(.scrolling)
            }
        }
    }

    private func layout(_ step: Step) -> some View {
        let scrolling = step == .scrolling || model.fans.count > 2
        let compact = step == .compact && model.fans.count <= 2
        // 14 apart, not 16: Quiet Fans fits under By hand at the panel's fixed height, also in manual mode.
        return VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            readings
            VStack(alignment: .leading, spacing: compact ? 6 : 8) {
                card(padding: compact ? 6 : 10)
                // One line under the card, the more urgent first: a fan standing still takes keep-awake's place.
                if let line = model.statusLine { statusLine(line) }
            }
            profile
            if !model.fanless {
                fans(scrolling: scrolling)
                VStack(alignment: .leading, spacing: 10) {
                    hand
                    quiet
                }
            }
        }
        // The scrolling fan rows take all the room there is: this keeps By hand off the footer.
        .padding(.bottom, scrolling ? 12 : 0)
    }

    /// The line under the card. The ones about the hot rule are buttons that open the Energy tab; a fan that stands
    /// still is only said, because that tab has nothing about fans.
    @ViewBuilder private func statusLine(_ line: PanelModel.StatusLine) -> some View {
        switch line {
        case .fanNotTurning(let sentence):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(t.amber).frame(width: 18)
                    .accessibilityHidden(true)
                Text(sentence).font(.ui(12)).lineSpacing(1.5).foregroundStyle(t.fg2).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
        case .sleepDisabled: linkedLine(line, "exclamationmark.triangle", LidWords.sleepDisabled)
        case .lidGuardActed(let acted): linkedLine(line, LidGuardWords.symbol(acted.action), LidGuardWords.overview(acted))
        case .lidSlept(let time): linkedLine(line, "moon.zzz", LidWords.slept(at: time))
        case .chargerNotEnough: linkedLine(line, Charger.symbol, Charger.Words.line(model.charger.state))
        case .keepAwakeOn(let until):
            let snapshot = KeepAwake.Snapshot(state: .on, expires: until)
            linkedLine(line, KeepAwake.cup, KeepAwake.Words.holding(snapshot))
        case .keepAwakeWaiting: linkedLine(line, KeepAwake.cup, KeepAwake.Words.waiting)
        case .keepAwakePaused(let floor): linkedLine(line, "battery.25percent", KeepAwake.Words.paused(floor: floor))
        case .holdingHot: linkedLine(line, "cup.and.saucer", String(localized: "Keeping the Mac awake while it’s hot"))
        case .hotBlocked: linkedLine(line, "battery.25percent", String(localized: "Not keeping the Mac awake: battery at 20% or less"))
        }
    }

    private func linkedLine(_ line: PanelModel.StatusLine, _ symbol: String, _ text: String) -> some View {
        Button {
            if let tab = line.destination { openTab(tab) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(t.neutralIcon).frame(width: 18)
                    .accessibilityHidden(true)
                Text(text).font(.ui(12)).foregroundStyle(t.fg2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(t.fg3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var profile: some View {
        let row = model.profile
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Profile").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                if let source = row.source {
                    HStack(spacing: 4) {
                        Image(systemName: row.onBattery ? "battery.50percent" : "powerplug").font(.system(size: 10))
                            .accessibilityHidden(true)
                        Text(source).font(.ui(11))
                    }
                    .foregroundStyle(t.fg2)
                }
                Spacer(minLength: 4)
                if row.paused { Text("paused").font(.ui(11)).foregroundStyle(t.fg2) }
                ProfileMenu(
                    selected: row.selected, t: t, paused: row.paused, disabled: row.disabled,
                    settings: (row.other, openSettings)
                ) { actions.setProfile(model.source ?? .ac, $0) }
            }
            .frame(minHeight: 24)
            if let text = row.text {
                Text(text).font(.ui(12)).lineSpacing(1.5).foregroundStyle(t.fg2).fixedSize(horizontal: false, vertical: true)
            } else if !model.fanless {
                curve
            }
        }
    }

    private var hand: some View {
        let control = model.hand
        let manual = control.isManual || pending != nil
        let percent = pending ?? control.percent
        let spokenPercent = control.isSuspended ? String(localized: "By hand, \(percent)%")
            : manual ? String(localized: "\(percent) percent, both fans") : String(localized: "Off, fans at \(percent) percent")
        let fill = manual ? t.manual : control.tone == .orange ? t.orange : control.tone == .red ? t.red : t.ladderGray
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("By hand").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                Spacer()
                Text(manual ? "\(percent)%" : String(localized: "Off")).font(.ui(13, manual ? .semibold : .medium)).monospacedDigit()
                    .foregroundStyle(manual ? t.fg : t.fg2)
            }
            HandSlider(percent: percent, fill: fill, track: t.track, enabled: control.enabled) { pending = $0 } commit: {
                pending = $0
                actions.setManual($0, control.timer(now: .now))
            }
            .accessibilityElement()
            .accessibilityLabel("By hand")
            .accessibilityValue(spokenPercent)
            .accessibilityAdjustableAction { direction in
                guard control.enabled else { return }
                actions.setManual(min(max(percent + (direction == .increment ? 5 : -5), 0), 100), control.timer(now: .now))
            }
            if control.isManual {
                HStack(spacing: 6) {
                    Text("For").font(.ui(12)).foregroundStyle(t.fg2)
                    Menu {
                        ForEach(ManualDuration.allCases, id: \.self) { duration in
                            if duration == .untilSwitchBack { Divider() }
                            Toggle(duration.label, isOn: Binding(get: { duration == control.duration }, set: { _ in
                                actions.setManual(control.percent, .choice(duration))
                            }))
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(control.duration.label).font(.ui(12, .medium))
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
                        }
                        .foregroundStyle(t.fg)
                        .padding(.leading, 8).padding(.trailing, 6)
                        .frame(height: 22)
                        .background(t.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Manual for: \(control.duration.label)")
                    Spacer(minLength: 0)
                    Text(control.until).font(.ui(12)).monospacedDigit().foregroundStyle(t.fg2)
                    if control.isSuspended {
                        Button {
                            pending = nil
                            actions.backToProfile()
                        } label: {
                            Text("Back to \(model.profile.selected.name)").font(.ui(12, .medium))
                                .foregroundStyle(t.fg).padding(.horizontal, 8).frame(minHeight: 22)
                                .background(t.control, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(minHeight: 22)
            }
            if !control.caption.isEmpty && (!control.isManual || control.isSuspended) {
                Text(control.caption).font(.ui(12)).lineSpacing(1.5).foregroundStyle(t.fg2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: control) { if let value = pending, control.confirms(value) { pending = nil } }
        .task(id: pending) {
            // If fancurve never confirms (it refused, or isn't there), let go of the value.
            guard pending != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { pending = nil }
        }
    }

    /// Quiet Fans, under By hand: on quiets the fans as a call does, off is End Now.
    private var quiet: some View {
        let on = pendingQuiet ?? model.quiet.on
        return HStack {
            Text(CallCard.accept).font(.ui(13, .semibold)).foregroundStyle(t.fg)
            Spacer()
            SettingsSwitch(on: on, label: CallCard.accept, disabled: !model.quiet.enabled, t: t) {
                pendingQuiet = !on
                actions.setQuiet(!on)
            }
        }
        .frame(minHeight: 20)
        .onChange(of: model.quiet) { if model.quiet.on == pendingQuiet { pendingQuiet = nil } }
        .task(id: pendingQuiet) {
            // If fancurve never confirms, show what the model says.
            guard pendingQuiet != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { pendingQuiet = nil }
        }
    }

    private var readings: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(model.hero.value).font(.ui(34, .semibold)).tracking(-0.68).monospacedDigit().foregroundStyle(t.fg)
                    Text(verbatim: "°C").font(.ui(17, .medium)).foregroundStyle(t.fg2)
                }
                caption(model.hero)
            }
            Spacer(minLength: 0)
            if let side = model.side {
                VStack(alignment: .trailing, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(side.value).font(.ui(20, .medium)).monospacedDigit().foregroundStyle(t.fg)
                        Text(verbatim: "°C").font(.ui(13)).foregroundStyle(t.fg2)
                    }
                    caption(side)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func caption(_ reading: ReadingLabel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(reading.label).font(.ui(12)).foregroundStyle(t.fg2).monospacedDigit()
            if let key = reading.key { Text(key).font(.key(11.5)).foregroundStyle(t.fg) }
        }
    }

    private func card(padding: CGFloat) -> some View {
        let tone: (background: Color, icon: Color, title: Color) = switch model.card.tone {
        case .orange: (t.orangeTint, t.orange, t.fg)
        case .neutral: (t.neutralTint, t.neutralIcon, t.fg)
        case .red: (t.redTint, t.red, t.redText)
        case .amber: (t.amberTint, t.amber, t.fg)
        case .blue: (t.manualTint, t.manual, t.fg)
        }
        let symbol = switch model.card.icon {
        case .fan: "fan"
        case .timer: "timer"
        case .alert: "exclamationmark.triangle"
        case .wake: "hourglass"
        case .hand: "hand.raised"
        case .call: "phone"
        }
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tone.icon)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.card.title).font(.ui(13, .semibold)).monospacedDigit().foregroundStyle(tone.title)
                    .frame(minHeight: 18)
                Text(ReportLink.text(model.card.detail.replacingOccurrences(of: " °C", with: "\u{A0}°C"), linked: report)).font(.ui(12)).lineSpacing(1.5).monospacedDigit().foregroundStyle(t.fg2)
                    .fixedSize(horizontal: false, vertical: true)
                if let button = model.card.button {
                    Button { model.card.action == .endQuiet ? actions.endQuiet() : actions.backToProfile() } label: {
                        Text(button).font(.ui(12, .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 26)
                            .background(t.manualButton, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let dots = model.card.dots {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(0..<FancurveStatus.warmTarget, id: \.self) { index in
                            Circle().fill(index < dots ? t.fg2 : t.track).frame(width: 6, height: 6)
                        }
                    }
                    Text("\(dots) of \(FancurveStatus.warmTarget)").font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2)
                }
                .frame(height: 18)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, padding)
        .background(tone.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var curve: some View {
        let ladder = model.ladder
        let fill = switch ladder.style {
        case .orange: t.orange
        case .red: t.red
        case .neutral: t.ladderGray
        case .would: Color.clear
        }
        return VStack(spacing: 5) {
                HStack(spacing: 2) {
                    ForEach(ladder.labels.indices, id: \.self) { index in
                        // The level in use, and where the way down stops, read first.
                        // Fan 0's speed; under the pointer every fan's, when they differ (each has its own levels).
                        Text(ladder.labels[index])
                            .font(.ui(11, index == ladder.level ? .semibold : .regular)).monospacedDigit()
                            .foregroundStyle(index == ladder.level || index == ladder.path?.stop ? t.fg : t.fg2)
                            .frame(maxWidth: .infinity)
                            .help(ladder.help.indices.contains(index) ? ladder.help[index] : "")
                    }
                }
                HStack(spacing: 2) {
                    ForEach(ladder.labels.indices, id: \.self) { index in
                        Capsule().fill(index == ladder.level ? fill : path(index, ladder).map { t.orange.opacity($0) } ?? t.track)
                            .help(ladder.help.indices.contains(index) ? ladder.help[index] : "")
                            .overlay {
                                if index == ladder.level, ladder.style == .would {
                                    Capsule().strokeBorder(t.fg3, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                                } else if index == ladder.path?.stop, index != ladder.level {
                                    // Where the way down stops at the average of now, dashed as a level the fans would take.
                                    Capsule().strokeBorder(t.orange, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                                }
                            }
                    }
                }
                .frame(height: 8)
                .overlay {
                    GeometryReader { geometry in
                        if let needle = ladder.needle {
                            RoundedRectangle(cornerRadius: 2).fill(t.fg)
                                .frame(width: 3, height: 18)
                                .background(RoundedRectangle(cornerRadius: 4).fill(t.panel).padding(-2))
                                .position(x: geometry.size.width * needle, y: geometry.size.height / 2)
                        }
                    }
                }
                GeometryReader { geometry in
                    ForEach(ladder.ticks.indices, id: \.self) { index in
                        Text(ladder.ticks[index]).font(.ui(11)).monospacedDigit().foregroundStyle(t.fg3).fixedSize()
                            .position(x: geometry.size.width * Double(index + 1) / Double(ladder.labels.count), y: 7)
                    }
                }
                .frame(height: 14)
        }
        .accessibilityHidden(true)
    }

    /// The way down's tint for a level: the next one stronger, the rest of the path paler; nil off it. The card says it in words.
    private func path(_ index: Int, _ ladder: Ladder) -> Double? {
        guard let path = ladder.path, path.contains(index), index != ladder.level else { return nil }
        return index == path.next ? 0.5 : 0.25
    }

    private func fans(scrolling: Bool) -> some View {
        let columns = FanColumns(model.fans, scale: scale)
        return VStack(spacing: 0) {
            row(height: nil, columns) {
                Text("Fan")
            } rpm: {
                rpmHeader
            } control: {
                Text("Control")
            }
            .font(.ui(11)).foregroundStyle(t.fg2)
            .padding(.bottom, 6)
            t.sep.frame(height: 0.5)
            if scrolling {
                // More fans than the panel has room for: the rows scroll in what is left, and the tabs, the
                // readings, By hand and the footer stay where they are.
                ScrollView { fanRows(columns) }
                    .frame(minHeight: 40, maxHeight: Double(model.fans.count) * 40.5)
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicatorsFlash(onAppear: true)
            } else {
                fanRows(columns)
            }
        }
    }

    private func fanRows(_ columns: FanColumns) -> some View {
        VStack(spacing: 0) {
            ForEach(model.fans.indices, id: \.self) { index in
                let fan = model.fans[index]
                row(height: 40, columns) {
                    Text(fan.name).font(.ui(13)).foregroundStyle(t.fg)
                } rpm: {
                    numbers(fan, columns)
                } control: {
                    HStack(spacing: 7) {
                        Circle().fill(fan.dot == .orange ? t.orange : fan.dot == .red ? t.red : fan.dot == .blue ? t.manual : t.ladderGray)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(fan.control).font(.ui(13)).foregroundStyle(t.fg)
                            Text(fan.detail).font(.ui(11, fan.notTurning ? .semibold : .regular)).monospacedDigit()
                                .foregroundStyle(fan.notTurning ? t.amber : t.fg2)
                        }
                        .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
                if index < model.fans.count - 1 { t.sep.frame(height: 0.5) }
            }
        }
    }

    private var rpmHeader: some View {
        Text("Min — \(Text("Current").fontWeight(.semibold).foregroundStyle(t.fg)) — Max rpm")
    }

    private func numbers(_ fan: FanRow, _ columns: FanColumns) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FanColumns.gap) {
            Text(fan.minimum).fixedSize().frame(width: columns.minimum, alignment: .trailing).foregroundStyle(t.fg2)
            Text(verbatim: "—").foregroundStyle(t.fg3)
            Text(fan.current).fontWeight(.bold).fixedSize().frame(width: columns.current, alignment: .trailing).foregroundStyle(t.fg)
            Text(verbatim: "—").foregroundStyle(t.fg3)
            Text(fan.maximum).fixedSize().frame(width: columns.maximum, alignment: .trailing).foregroundStyle(t.fg2)
        }
        .font(.ui(13)).monospacedDigit().lineLimit(1)
    }

    private func row(
        height: CGFloat?, _ columns: FanColumns, @ViewBuilder name: () -> some View, @ViewBuilder rpm: () -> some View,
        @ViewBuilder control: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            name().fixedSize().frame(width: columns.name, alignment: .leading)
            rpm().fixedSize().frame(width: columns.rpm, alignment: .leading)
            control().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: height)
    }
}

/// The fan table's column widths, worked out once for all the rows from the words and numbers they show, in the fonts the
/// table draws them in: the names as wide as the longest (44 at least); each number column as wide as its widest value
/// (38, 42, 38 at least), so five digits (a maximum that reads 65,535) widen it instead of running into the dash; the rpm
/// column as wide as its numbers or the header's words (164 at least). So Control lines up whatever the language, the
/// digits or the number of fans.
struct FanColumns: Equatable {
    static let gap = 4.0
    var name = 44.0, minimum = 38.0, current = 42.0, maximum = 38.0, rpm = 164.0

    /// `scale`: the display's pixels per point. SwiftUI lays a text out on whole pixels, so its width is rounded up to one.
    init(_ fans: [FanRow], scale: Double) {
        let label = NSFont.systemFont(ofSize: 13)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let bold = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        let scale = max(scale, 1)
        func width(_ text: NSAttributedString) -> Double { (text.size().width * scale).rounded(.up) / scale }
        func widest(_ texts: [String], _ font: NSFont, least: Double) -> Double {
            texts.reduce(least) { max($0, width(NSAttributedString(string: $1, attributes: [.font: font]))) }
        }
        // The rows' names at 13 pt and the column's header at 11 pt: with no rows French "Ventilateur" must fit too.
        name = widest(fans.map(\.name), label, least: max(name, width(NSAttributedString(
            string: String(localized: "Fan"), attributes: [.font: NSFont.systemFont(ofSize: 11)]))))
        minimum = widest(fans.map(\.minimum), digits, least: minimum)
        current = widest(fans.map(\.current), bold, least: current)
        maximum = widest(fans.map(\.maximum), digits, least: maximum)
        let dash = width(NSAttributedString(string: "—", attributes: [.font: digits]))
        // The header: "Min — Current — Max rpm", at 11 pt with "Current" semibold.
        let word = String(localized: "Current")
        let header = NSMutableAttributedString(
            string: String(localized: "Min — \(word) — Max rpm"), attributes: [.font: NSFont.systemFont(ofSize: 11)])
        let range = (header.string as NSString).range(of: word)
        if range.location != NSNotFound { header.addAttribute(.font, value: NSFont.systemFont(ofSize: 11, weight: .semibold), range: range) }
        rpm = max(rpm, minimum + current + maximum + 2 * dash + 4 * Self.gap, width(header))
    }
}

/// A Control Center–style slider in steps of 5: the fill ends under the middle of the knob.
struct HandSlider: View {
    let percent: Int
    let fill: Color
    let track: Color
    let enabled: Bool
    let change: (Int) -> Void
    let commit: (Int) -> Void

    var body: some View {
        GeometryReader { geometry in
            let travel = geometry.size.width - 22
            let left = Double(percent) / 100 * travel
            ZStack(alignment: .leading) {
                track
                fill.frame(width: left + 11)
            }
            .clipShape(Capsule())
            .overlay(alignment: .leading) {
                if enabled {
                    Circle().fill(.white).frame(width: 22, height: 22)
                        .shadow(color: .black.opacity(0.32), radius: 1.5, y: 1)
                        .overlay(Circle().strokeBorder(.black.opacity(0.16), lineWidth: 0.5))
                        .offset(x: left)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { change(ManualSpeed.snapped((Double($0.location.x) - 11) / travel)) }
                .onEnded { commit(ManualSpeed.snapped((Double($0.location.x) - 11) / travel)) },
                isEnabled: enabled)
        }
        .frame(height: 22)
    }
}
