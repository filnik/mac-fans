import SwiftUI

/// The live Power card and the fan service's minute samples.
struct BatteryView: View {
    private let snapshot: Charger.Snapshot
    private let history: PowerHistoryLoad
    private let now: Date
    private let t: Theme
    private let events: [EventRecord]
    private let retry: () -> Void
    @State private var range: HistoryRange
    @State private var batteryFocus: Bool
    @State private var hover: HoverState
    @State private var cache = SeriesCache<Key, PowerHistorySeries>()

    private struct Key: Equatable {
        var range: HistoryRange
        var now: Date
        var history: PowerHistoryLoad
        var events: [EventRecord]
    }

    private let width = PanelView.size.width - 32
    private let plotX = 34.0
    private let plotWidth = PanelView.size.width - 96
    private let tall = 76.0
    private let short = 30.0
    private let shortTop = 97.0
    private var plotsHeight: Double { shortTop + short }

    init(
        snapshot: Charger.Snapshot, history: PowerHistoryLoad, now: Date, t: Theme, events: [EventRecord] = [],
        range: HistoryRange = .sixHours, batteryFocus: Bool = false, hover: Double? = nil, retry: @escaping () -> Void = {}
    ) {
        self.snapshot = snapshot
        self.history = history
        self.now = now
        self.t = t
        self.events = events
        self.retry = retry
        _range = State(initialValue: range)
        _batteryFocus = State(initialValue: batteryFocus)
        _hover = State(initialValue: HoverState(hover.map { 1 + ($0 - Self.minute(now).timeIntervalSince1970) / range.seconds }))
    }

    private static func minute(_ date: Date) -> Date {
        let step = PowerHistorySeries.step
        return Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / step) * step)
    }

    var body: some View {
        let end = Self.minute(now)
        let series = cache.value(for: Key(range: range, now: end, history: history, events: events)) {
            let records = if case .ready(let samples) = history { samples } else { [] as [PowerHistoryRecord] }
            return PowerHistorySeries(range: range, now: end, records: records, events: events)
        }
        VStack(alignment: .leading, spacing: 14) {
            PowerCard(snapshot: snapshot, t: t)
            VStack(alignment: .leading, spacing: 8) {
                Text("Power history").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                SegmentedBar(items: HistoryRange.allCases.map(\.label),
                             selected: HistoryRange.allCases.firstIndex(of: range) ?? 0, t: t) {
                    range = HistoryRange.allCases[$0]
                    hover.fraction = nil
                }
                VStack(alignment: .leading, spacing: 6) {
                    SegmentedBar(items: [String(localized: "Power"), String(localized: "Battery")],
                                 selected: batteryFocus ? 1 : 0, t: t) { batteryFocus = $0 == 1 }
                        .frame(width: 176)
                    HoverReader(hover) { fraction in
                        if series.hasData { readout(series, fraction: fraction) }
                        else { Color.clear.frame(height: 31).accessibilityHidden(true) }
                    }
                    .frame(minHeight: 31, alignment: .topLeading)
                    chart(series)
                }
                .padding(.top, 2)
                summary(series)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private func readout(_ series: PowerHistorySeries, fraction: Double?) -> some View {
        let index = fraction.map { series.index(at: $0) } ?? series.latestIndex
        let date = index.map { series.points[$0].time } ?? fraction.map(series.time(at:)) ?? series.end
        let point = index.map { series.points[$0] }
        let sleep = point == nil ? series.sleep(at: date) : nil
        return VStack(alignment: .leading, spacing: 1) {
            FlowLayout(columnSpacing: 6, rowSpacing: 1) {
                Text(fraction == nil ? String(localized: "axis.now", defaultValue: "Now") : Format.time(date))
                    .fontWeight(.semibold).foregroundStyle(t.fg).monospacedDigit()
                if let sleep {
                    Label("Asleep", systemImage: "moon.fill").foregroundStyle(t.fg2)
                    Text(span(sleep)).monospacedDigit()
                } else if let point, let source = point.source, let index {
                    sourceLabel(source, percent: point.record.percent)
                    if let interval = intervalLabel(series, index: index, source: source) {
                        Text(interval).monospacedDigit()
                    }
                }
            }
            FlowLayout(columnSpacing: 10, rowSpacing: 1) {
                if batteryFocus { batteryReading(point) }
                reading(String(localized: "Charger delivery"), value: point?.delivery.map(Charger.Words.watts), line: t.blue)
                reading(String(localized: "Mac draw"), value: point?.draw.map(Charger.Words.watts), line: t.macDraw, dashed: true)
                if !batteryFocus { batteryReading(point) }
            }
        }
        .font(.ui(11)).foregroundStyle(t.fg2)
        .accessibilityElement(children: .combine)
    }

    private func batteryReading(_ point: PowerHistorySeries.Point?) -> some View {
        let level = point?.record.percent.map(percent) ?? "—"
        let watts = point?.battery.map(Charger.Words.signed) ?? "—"
        return reading(String(localized: "Battery"), value: level + " · " + watts, line: batteryFocus ? t.fg2 : nil)
    }

    private func reading(_ name: String, value: String?, line: Color?, dashed: Bool = false) -> some View {
        HStack(spacing: 5) {
            if let line {
                if dashed {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 1))
                        p.addLine(to: CGPoint(x: 10, y: 1))
                    }
                    .stroke(line, style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
                    .frame(width: 10, height: 2)
                } else {
                    Capsule().fill(line).frame(width: 10, height: 2)
                }
            }
            Text(name)
            Text(value ?? "—").fontWeight(.semibold).foregroundStyle(t.fg).monospacedDigit()
        }
        .fixedSize()
    }

    private func sourceLabel(_ source: PowerHistorySeries.Source, percent charge: Int?) -> some View {
        HStack(spacing: 6) {
            switch source {
            case .battery:
                RoundedRectangle(cornerRadius: 2).fill(t.track).frame(width: 8, height: 8)
                Text("Not plugged in")
            case .draining:
                Stripes.warning(t).frame(width: 8, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                Text("Battery drains while plugged in").foregroundStyle(t.amber)
            case .usingBattery:
                Stripes.calm(t).frame(width: 8, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                Text(Charger.Words.usedBattery)
            case .charging:
                RoundedRectangle(cornerRadius: 2).fill(t.green).frame(width: 8, height: 8)
                Text("Charging")
            case .paused:
                if let charge {
                    Text("Charging paused at \(percent(charge))")
                } else {
                    Text("Charging paused")
                }
            case .pluggedIn:
                Text("Plugged in")
            }
        }
    }

    private func intervalLabel(_ series: PowerHistorySeries, index: Int, source: PowerHistorySeries.Source) -> String? {
        let run = series.sourceRun(at: index)
        let end = run.boundary ?? run.last
        guard end.time > run.first.time else { return nil }
        let ongoing = run.boundary == nil && series.end.timeIntervalSince(end.time) <= PowerHistorySeries.step
        let label = ongoing ? String(localized: "from \(Format.time(run.first.time))")
            : span(TimeSpan(from: run.first.time, to: end.time))
        if run.hasPercent, source == .draining || source == .usingBattery || source == .battery,
           let a = run.first.charge, let b = end.charge {
            let rate = Format.whole((a - b) * 3600 / end.time.timeIntervalSince(run.first.time))
            if rate > 0 { return label + " · " + String(localized: "\(rate) pp/h") }
        }
        return label
    }

    private func chart(_ series: PowerHistorySeries) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                PowerHistoryPlot(series: series, batteryFocus: batteryFocus, tall: tall, short: short, shortTop: shortTop, t: t)
                    .equatable()
                    .frame(width: plotWidth, height: plotsHeight)
                    .offset(x: plotX)
                    .accessibilityHidden(true)
                caption(series).offset(x: plotX, y: tall + 4)
                if series.hasData {
                    scaleLabels(series, power: !batteryFocus, height: tall)
                    scaleLabels(series, power: batteryFocus, height: short).offset(y: shortTop)
                    if batteryFocus && range == .sixHours {
                        chargeLabels(series).allowsHitTesting(false)
                    }
                    Color.clear.contentShape(Rectangle())
                        .frame(width: plotWidth, height: plotsHeight)
                        .onContinuousHover { hover.move($0, width: plotWidth) }
                        .offset(x: plotX)
                        .accessibilityHidden(true)
                    HoverReader(hover) { fraction in
                        if let fraction {
                            let index = series.index(at: fraction)
                            let point = index.map { series.points[$0] }
                            let at = point.map { series.fraction($0.time) } ?? fraction
                            marker(series, point: point, x: plotX + plotWidth * at)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                } else {
                    message.frame(width: plotWidth, height: tall).offset(x: plotX)
                }
            }
            .frame(width: width, height: plotsHeight, alignment: .topLeading)
            AxisLabels(labels: series.axis, t: t) { plotX + plotWidth * series.fraction($0) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var message: some View {
        switch history {
        case .loading:
            Text("Loading power history…").font(.ui(11)).foregroundStyle(t.fg2)
        case .ready:
            Text("No history for this range yet").font(.ui(11)).foregroundStyle(t.fg2)
        case .failed:
            VStack(spacing: 8) {
                Text("Power history unavailable.").font(.ui(11)).foregroundStyle(t.fg2)
                Button(action: retry) {
                    Text("Retry").font(.ui(12, .medium)).foregroundStyle(t.fg)
                        .padding(.horizontal, 12).frame(height: 24)
                        .background(t.control, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func scaleLabels(_ series: PowerHistorySeries, power: Bool, height: Double) -> some View {
        let scale = PowerPlotScale(series: series, power: power, height: height, compact: height == short)
        return ZStack(alignment: .topLeading) {
            ForEach(scale.ticks, id: \.self) { value in
                Text(power ? Charger.Words.watts(value) : percent(Format.whole(value)))
                    .font(.ui(10)).monospacedDigit().foregroundStyle(t.fg3)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: plotX - 6, alignment: .trailing)
                    .position(x: (plotX - 6) / 2, y: height == short ? min(max(scale.y(value), 5), height - 5) : scale.y(value))
            }
        }
        .frame(width: plotX, height: height)
        .accessibilityHidden(true)
    }

    private func caption(_ series: PowerHistorySeries) -> some View {
        HStack(spacing: 6) {
            Text(batteryFocus ? String(localized: "Power") : String(localized: "Battery")).fontWeight(.medium)
            if batteryFocus && series.hasData {
                Text(verbatim: String(localized: "Charger delivery") + " · " + String(localized: "Mac draw"))
                    .foregroundStyle(t.fg)
            } else if let from = series.summary.from, let to = series.summary.to {
                let drain = series.summary.drain
                let steps = if let drain, series.summary.recovery != nil { [from, drain.to, to] } else { [from, to] }
                Text(steps.map(percent).joined(separator: " → ")).foregroundStyle(t.fg).monospacedDigit()
            }
        }
        .font(.ui(11)).foregroundStyle(t.fg2)
        .lineLimit(1)
    }

    private func chargeLabels(_ series: PowerHistorySeries) -> some View {
        let scale = PowerPlotScale(series: series, power: false, height: tall, compact: false)
        let first = series.points.first { $0.charge != nil }
        let latest = series.latestIndex.map { series.points[$0] }
        return ZStack(alignment: .topLeading) {
            if let first, let charge = first.record.percent, series.fraction(first.time) < 0.85 {
                Text(percent(charge))
                    .offset(x: plotWidth * series.fraction(first.time) + 5, y: max(0, scale.y(Double(charge)) - 14))
            }
            if let low = series.summary.drain, let first, let latest,
               series.fraction(low.lowAt) - series.fraction(first.time) > 0.13,
               series.fraction(latest.time) - series.fraction(low.lowAt) > 0.22 {
                let x = plotWidth * series.fraction(low.lowAt), y = scale.y(Double(low.to))
                Circle().fill(t.panel).overlay { Circle().strokeBorder(t.fg, lineWidth: 1.25) }
                    .frame(width: 7, height: 7).position(x: x, y: y)
                Text(verbatim: percent(low.to) + " · " + Format.time(low.lowAt))
                    .offset(x: x + 7, y: y - 6)
            }
            if let latest, latest.source == .paused, let charge = latest.record.percent,
               let recovery = series.summary.recovery, recovery.amount > 0 {
                Text("Charging paused at \(percent(charge))")
                    .frame(width: plotWidth, alignment: .trailing)
                    .offset(y: max(0, scale.y(Double(charge)) - 15))
            }
        }
        .font(.ui(10)).foregroundStyle(t.fg2).monospacedDigit()
        .frame(width: plotWidth, height: tall, alignment: .topLeading)
        .offset(x: plotX)
        .accessibilityHidden(true)
    }

    private func marker(_ series: PowerHistorySeries, point: PowerHistorySeries.Point?, x: Double) -> some View {
        let watts = PowerPlotScale(series: series, power: true, height: batteryFocus ? short : tall, compact: batteryFocus)
        let battery = PowerPlotScale(series: series, power: false, height: batteryFocus ? tall : short, compact: !batteryFocus)
        return ZStack(alignment: .topLeading) {
            Path { p in
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: tall))
                p.move(to: CGPoint(x: x, y: shortTop))
                p.addLine(to: CGPoint(x: x, y: plotsHeight))
            }
            .stroke(t.rule, lineWidth: 1)
            if let value = point?.delivery { dot(t.blue, x: x, y: watts.y(value) + (batteryFocus ? shortTop : 0)) }
            if let value = point?.draw { dot(t.macDraw, x: x, y: watts.y(value) + (batteryFocus ? shortTop : 0)) }
            if let value = point?.charge { dot(t.fg2, x: x, y: battery.y(value) + (batteryFocus ? 0 : shortTop)) }
        }
    }

    private func dot(_ color: Color, x: Double, y: Double) -> some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .background { Circle().fill(t.panel).frame(width: 11, height: 11) }
            .position(x: x, y: y)
    }

    private func summary(_ series: PowerHistorySeries) -> some View {
        let values = series.summary
        let undetermined = values.from == nil ? "—" : String(localized: "None")
        let drop = values.drain.map { pp(String($0.amount)) }
        let recovered = values.recovery.flatMap { recovery in
            values.drain.map {
                String(localized: "\(recovery.amount) of \($0.amount) pp", comment: "Recovered percentage points, of the drain")
            }
        }
        let net = values.net.map { pp($0 == 0 ? "0" : ($0 > 0 ? "+" : "−") + String(abs($0))) }
        return VStack(alignment: .leading, spacing: 4) {
            Rectangle().fill(t.sep).frame(height: 0.5).padding(.bottom, 4)
            Group {
                if let recorded = series.recordedSpan {
                    Text("\(span(recorded)) recorded").font(.ui(11)).foregroundStyle(t.fg2).monospacedDigit()
                } else {
                    Color.clear.frame(height: 14).accessibilityHidden(true)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                statistic(String(localized: "Drained"), value: drop ?? undetermined, detail: chain(values.drain?.from, values.drain?.to))
                statistic(String(localized: "Recovered"), value: recovered ?? undetermined, detail: values.recovery.map {
                    String(localized: "in \(Format.duration($0.elapsed))", comment: "Elapsed time for a battery charge recovery")
                })
                statistic(String(localized: "Net, first to last"), value: net ?? "—", detail: chain(values.from, values.to))
            }
        }
    }

    private func statistic(_ label: String, value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.ui(11)).foregroundStyle(t.fg2)
            Text(value).font(.ui(13, .semibold)).foregroundStyle(t.fg).monospacedDigit()
            if let detail { Text(detail).font(.ui(11)).foregroundStyle(t.fg2).monospacedDigit() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func chain(_ from: Int?, _ to: Int?) -> String? {
        guard let from, let to else { return nil }
        return percent(from) + " → " + percent(to)
    }

    private func percent(_ value: Int) -> String { String(localized: "\(value)%") }
    private func pp(_ value: String) -> String { String(localized: "\(value) pp", comment: "Battery change, in percentage points") }

    private func span(_ span: TimeSpan) -> String {
        if Calendar.current.isDate(span.from, inSameDayAs: span.to) {
            return Format.time(span.from) + "–" + Format.time(span.to)
        }
        return Format.dayTime(span.from) + "–" + Format.dayTime(span.to)
    }
}

private struct PowerPlotScale {
    let series: PowerHistorySeries
    let power: Bool
    let height: Double
    let compact: Bool
    var top: Double { power ? series.wattsTop : 100 }
    var bottom: Double { power ? 0 : series.chargeBottom }
    var ticks: [Double] { compact ? [top, bottom] : [top, (top + bottom) / 2, bottom] }

    func y(_ value: Double) -> Double {
        // Keep the edge strokes visible even on the baseline, retaining identical coordinates for the readout.
        return 1 + (height - 2) * (1 - (min(max(bottom, value), top) - bottom) / (top - bottom))
    }
}

/// Only the readout and reference rule observe hover. The traces and fills share this canvas.
private struct PowerHistoryPlot: View, Equatable {
    let series: PowerHistorySeries
    let batteryFocus: Bool
    let tall: Double
    let short: Double
    let shortTop: Double
    let t: Theme

    nonisolated static func == (left: Self, right: Self) -> Bool {
        // The panel color distinguishes the two palettes. Skip canvas work while only the live Power card changes.
        left.series.id == right.series.id && left.batteryFocus == right.batteryFocus && left.t.panel == right.t.panel
            && left.tall == right.tall && left.short == right.short && left.shortTop == right.shortTop
    }

    var body: some View {
        Canvas { context, size in
            for sleep in series.sleeps where series.hasData {
                let left = x(sleep.from, size.width), right = x(sleep.to, size.width)
                context.fill(Path(CGRect(x: left, y: 0, width: right - left, height: size.height)), with: .color(t.sleep))
                if right - left >= 11 {
                    let moon = Text(Image(systemName: "moon.fill")).font(.ui(8)).foregroundStyle(t.sleepIcon)
                    context.draw(moon, at: CGPoint(x: (left + right) / 2, y: 7))
                }
            }
            plot(context, power: !batteryFocus, size: CGSize(width: size.width, height: tall), top: 0)
            plot(context, power: batteryFocus, size: CGSize(width: size.width, height: short), top: shortTop)
        }
    }

    private func x(_ date: Date, _ width: Double) -> Double { series.fraction(date) * width }

    private func plot(_ source: GraphicsContext, power: Bool, size: CGSize, top: Double) {
        let scale = PowerPlotScale(series: series, power: power, height: size.height, compact: top > 0)
        var context = source
        context.translateBy(x: 0, y: top)
        context.clip(to: Path(CGRect(origin: .zero, size: size)))
        var grid = Path()
        for value in scale.ticks {
            let y = scale.y(value)
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: size.width, y: y))
        }
        for tick in series.axis where tick.anchor == .center {
            let x = x(tick.time, size.width)
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: size.height))
        }
        context.stroke(grid, with: .color(t.grid), lineWidth: 1)
        if power {
            var baseline = Path()
            let y = scale.y(0)
            baseline.move(to: CGPoint(x: 0, y: y))
            baseline.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(baseline, with: .color(t.base), lineWidth: 1)
        }

        let tint = colorAreas(scale, size: size)
        context.fill(tint.green, with: .color(t.greenTint))
        for (area, look) in [(tint.amber, Stripes.warning(t)), (tint.gray, .calm(t))] where !area.isEmpty {
            var stripes = context
            stripes.clip(to: area)
            Stripes.draw(
                in: stripes, size: size, color: power ? look.color : look.color.opacity(0.35), tint: look.tint,
                lineWidth: power ? 2.5 : 1.5)
        }

        if power {
            trace(\.delivery, color: t.blue, width: scale.compact ? 1.5 : 2, scale: scale, size: size, context: context)
            trace(\.draw, color: t.macDraw, width: scale.compact ? 1.25 : 1.5, dash: scale.compact ? [3, 2] : [4, 3],
                  scale: scale, size: size, context: context)
        } else {
            trace(\.charge, color: t.fg2, width: scale.compact ? 1.75 : 2, scale: scale, size: size, context: context)
            trace(\.charge, color: t.green, width: scale.compact ? 2.25 : 2.5, scale: scale, size: size, context: context, chargingOnly: true)
        }
    }

    private func colorAreas(_ scale: PowerPlotScale, size: CGSize) -> (amber: Path, gray: Path, green: Path) {
        var amber = Path(), gray = Path(), green = Path()
        let power = scale.power
        guard power || !scale.compact else { return (amber, gray, green) }
        for (a, b) in zip(series.points, series.points.dropFirst()) {
            guard b.follows(a), a.source == b.source, let source = b.source, [.charging, .draining, .usingBattery].contains(source) else { continue }
            let left = x(a.time, size.width), right = x(b.time, size.width)
            let corners: [CGPoint]
            if power {
                guard let aIn = a.delivery, let bIn = b.delivery, let aDraw = a.draw, let bDraw = b.draw else { continue }
                corners = [
                    CGPoint(x: left, y: scale.y(max(aIn, aDraw))), CGPoint(x: right, y: scale.y(max(bIn, bDraw))),
                    CGPoint(x: right, y: scale.y(min(bIn, bDraw))), CGPoint(x: left, y: scale.y(min(aIn, aDraw)))
                ]
            } else {
                guard a.charge != nil, b.charge != nil else { continue }
                corners = [CGPoint(x: left, y: 0), CGPoint(x: right, y: 0),
                           CGPoint(x: right, y: size.height), CGPoint(x: left, y: size.height)]
            }
            switch source {
            case .draining: amber.addLines(corners); amber.closeSubpath()
            case .usingBattery: gray.addLines(corners); gray.closeSubpath()
            default: green.addLines(corners); green.closeSubpath()
            }
        }
        return (amber, gray, green)
    }

    private func trace(
        _ metric: KeyPath<PowerHistorySeries.Point, Double?>, color: Color, width: Double, dash: [CGFloat] = [],
        scale: PowerPlotScale, size: CGSize, context: GraphicsContext, chargingOnly: Bool = false
    ) {
        var path = Path(), isolated = Path()
        var last: (PowerHistorySeries.Point, CGPoint)?
        var connected = false

        func finishRun() {
            if let (_, position) = last, !connected {
                isolated.addEllipse(in: CGRect(x: position.x - width / 2, y: position.y - width / 2, width: width, height: width))
            }
            connected = false
        }

        for point in series.points {
            guard let value = point[keyPath: metric] else {
                if !chargingOnly { finishRun() }
                connected = false
                last = nil
                continue
            }
            let position = CGPoint(x: x(point.time, size.width), y: scale.y(value))
            if let (prior, previous) = last, point.follows(prior), !chargingOnly || point.source == .charging {
                if !connected { path.move(to: previous) }
                path.addLine(to: position)
                connected = true
            } else {
                if !chargingOnly { finishRun() }
                connected = false
            }
            last = (point, position)
        }
        if !chargingOnly { finishRun() }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: dash.isEmpty ? .round : .butt, lineJoin: .round, dash: dash))
        context.fill(isolated, with: .color(color))
    }
}
