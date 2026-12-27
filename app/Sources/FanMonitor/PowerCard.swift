import SwiftUI

extension Charger {
    /// The flow bar's parts, in watts: what the charger gives splits into the Mac's share and the battery's; past the
    /// charger, the Mac runs on the battery. Drawn against the charger's rating.
    struct Flow: Sendable, Equatable {
        var fromCharger = 0.0
        var fromBattery = 0.0
        var charge = 0.0
        var spare = 0.0
        var rated: Double?
        var scale = 1.0

        init(_ reading: Reading) {
            fromCharger = min(reading.load, max(reading.powerIn, 0))
            fromBattery = max(0, min(-reading.battery, reading.load - fromCharger))
            charge = max(0, reading.battery)
            rated = reading.rated
            spare = max(0, (rated ?? 0) - fromCharger - charge)
            scale = max(rated ?? 0, fromCharger + fromBattery + charge, 1)
        }
    }
}

/// The Power card at the top of the Battery tab: the charger's watts split into the Mac's and the battery's, then a verdict.
struct PowerCard: View, SettingsRows {
    let snapshot: Charger.Snapshot
    let t: Theme

    var body: some View {
        if let verdict = Charger.Words.verdict(snapshot) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Power").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                group { card }
                verdictLine(verdict)
            }
        }
    }

    private var plugged: Bool { snapshot.reading?.pluggedIn == true }

    @ViewBuilder private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let reading = snapshot.reading, plugged {
                bar(Charger.Flow(reading))
                legend(reading, Charger.Flow(reading))
            } else if let reading = snapshot.reading {
                legend(reading, nil).padding(.top, 8)
            }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 11, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        let label = snapshot.state == .onBattery ? String(localized: "Charger") : String(localized: "Charger gives")
        let value: String
        var rest = ""
        if let reading = snapshot.reading, plugged {
            value = Charger.Words.watts(reading.powerIn)
            if let rated = reading.rated { rest = " " + String(localized: "of \(Int(rated.rounded())) W") }
        } else if snapshot.state == .onBattery {
            value = String(localized: "Not plugged in")
        } else {
            value = "—"
        }
        let dim = snapshot.state == .unavailable
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.ui(13)).foregroundStyle(t.fg)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Text(value).font(.ui(13, .medium)).foregroundStyle(dim ? t.fg3 : t.fg)
                Text(rest).font(.ui(13)).foregroundStyle(t.fg2)
            }
            .monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: The bar

    /// The battery's share is amber only while the card warns.
    private var batteryStripes: Stripes { snapshot.warns ? .warning(t) : .calm(t) }

    private func bar(_ flow: Charger.Flow) -> some View {
        let parts: [(Double, AnyView)] = [
            (flow.fromCharger, AnyView(t.blue)),
            (flow.fromBattery, AnyView(batteryStripes)),
            (flow.charge, AnyView(t.green)),
        ].filter { $0.0 > 0 }
        let tick = flow.rated.map { $0 / flow.scale }
        return VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                            part.1.frame(width: width * part.0 / flow.scale)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(width: width, height: 8, alignment: .leading)
                    .background(t.track)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    if let tick {
                        RoundedRectangle(cornerRadius: 1).fill(t.fg).frame(width: 1.5, height: 14)
                            .offset(x: max(0, width * tick - 1.5))
                    }
                }
                .frame(height: 8)
            }
            .frame(height: 8)
            .padding(.top, 10)
            .accessibilityHidden(true)
            if let rated = flow.rated {
                tickLabel(Charger.Words.watts(rated), at: tick ?? 1)
            }
        }
    }

    private func tickLabel(_ text: String, at fraction: Double) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            Text(text).font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2).fixedSize()
                .alignmentGuide(.leading) { size in fraction >= 0.999 ? size.width - width : size.width / 2 - width * fraction }
                .frame(width: width, alignment: .leading)
        }
        .frame(height: 15)
        .accessibilityHidden(true)
    }

    private func verdictLine(_ verdict: Charger.Words.Verdict) -> some View {
        let color: Color = switch verdict.tone {
        case .good: t.green
        case .info: t.fg2
        case .warning: t.amber
        }
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: verdict.symbol).font(.system(size: 11)).foregroundStyle(color).frame(width: 14, height: 15)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verdict.text).font(.ui(11)).lineSpacing(2).foregroundStyle(verdict.tone == .warning ? t.amber : t.fg2)
                if let advice = verdict.advice { Text(advice).font(.ui(11)).lineSpacing(2).foregroundStyle(t.fg2) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    // MARK: The legend

    private struct Item: Identifiable {
        var id: String { label }
        var label: String
        var value: String
        var swatch: AnyView
    }

    private func legend(_ reading: Charger.Reading, _ flow: Charger.Flow?) -> some View {
        var items = [Item(label: String(localized: "Mac", comment: "The Power card's legend: what the Mac uses"), value: Charger.Words.watts(reading.load), swatch: AnyView(t.blue))]
        if let flow {
            if flow.fromBattery >= 0.5 {
                items.append(Item(label: String(localized: "From the battery"), value: Charger.Words.watts(flow.fromBattery), swatch: AnyView(batteryStripes)))
            }
            if flow.charge >= 0.5 {
                items.append(Item(label: String(localized: "Battery"), value: Charger.Words.signed(reading.battery), swatch: AnyView(t.green)))
            }
            if flow.spare >= 0.5, snapshot.state != .noPower {
                items.append(Item(label: String(localized: "Spare", comment: "The Power card's legend: what the charger has left"), value: Charger.Words.watts(flow.spare), swatch: AnyView(t.track)))
            }
        } else {
            items.append(Item(label: String(localized: "Battery"), value: Charger.Words.signed(reading.battery), swatch: AnyView(t.amber)))
        }
        return FlowLayout(columnSpacing: 14, rowSpacing: 4) {
            ForEach(items) { item in
                HStack(spacing: 5) {
                    item.swatch.frame(width: 8, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(t.sep, lineWidth: 0.5))
                    Text(item.label).font(.ui(11)).foregroundStyle(t.fg2)
                    Text(item.value).font(.ui(11)).monospacedDigit().foregroundStyle(t.fg)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 8)
    }
}

/// Diagonal stripes: the part of the Mac's load the battery carries.
struct Stripes: View {
    let color: Color
    let tint: Color

    static func warning(_ t: Theme) -> Stripes { Stripes(color: t.amber, tint: t.amberTint) }
    static func calm(_ t: Theme) -> Stripes { Stripes(color: t.barGray, tint: t.track) }

    var body: some View {
        Canvas { context, size in
            Self.draw(in: context, size: size, color: color, tint: tint)
        }
    }

    static func draw(in context: GraphicsContext, size: CGSize, color: Color, tint: Color, lineWidth: CGFloat = 2.5) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(tint))
        var path = Path()
        var x = -size.height
        while x < size.width {
            path.move(to: CGPoint(x: x, y: size.height))
            path.addLine(to: CGPoint(x: x + size.height, y: 0))
            x += 5
        }
        context.stroke(path, with: .color(color), lineWidth: lineWidth)
    }
}

/// Items in rows that wrap, left to right.
struct FlowLayout: Layout {
    var columnSpacing: CGFloat
    var rowSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal.width ?? .infinity, subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(bounds.width, subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + columnSpacing
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
        var y: CGFloat = 0
    }

    private func arrange(_ available: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let extra = rows[rows.count - 1].indices.isEmpty ? 0 : columnSpacing
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + extra + size.width > available {
                let last = rows[rows.count - 1]
                rows.append(Row(y: last.y + last.height + rowSpacing))
            }
            let gap = rows[rows.count - 1].indices.isEmpty ? 0 : columnSpacing
            rows[rows.count - 1].indices.append(index)
            rows[rows.count - 1].width += gap + size.width
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
        }
        return rows
    }
}

extension SettingsView {
    /// "Notifications": the one the app sends about the charger.
    var notificationsSection: some View {
        let label = String(localized: "Notify when the charger isn’t enough")
        return section("Notifications") {
            row(height: 44) {
                Text(label).font(.ui(13)).foregroundStyle(t.fg).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                SettingsSwitch(on: model.chargerNotice, label: label, t: t) { actions.setChargerNotice(!model.chargerNotice) }
            }
        } note: {
            String(localized: "When the battery drains for 2 minutes while the Mac is plugged in, unless macOS chose to use it. Once each time you plug in.")
        }
    }
}
