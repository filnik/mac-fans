import SwiftUI

/// Chip temperature over the curve's bands, the events lane and the fans, from 10 minutes to 7 days.
struct HistoryView: View {
    let model: PanelModel
    let history: History
    let rings: RingData
    let t: Theme
    @State private var range: HistoryRange
    /// Where the pointer is across the plots; only the readout reads it.
    @State private var hover: HoverState
    @State private var cache = SeriesCache<HistoryKey, Built>()

    init(model: PanelModel, history: History, rings: RingData, t: Theme, range: HistoryRange = .tenMinutes, hover: Double? = nil) {
        (self.model, self.history, self.rings, self.t) = (model, history, rings, t)
        _range = State(initialValue: range)
        _hover = State(initialValue: HoverState(hover))
    }

    /// The series of a range with its scale, built when the data or the range changes.
    private struct Built {
        var series: HistorySeries
        var scale: Scale
    }

    /// The panel inside its margins; the plots leave 34 pt for the labels on their left and 30 pt on their right.
    private let width = PanelView.size.width - 32, plotX = 34.0, plotWidth = PanelView.size.width - 96
    private let chipTop = 60.0, chipHeight = 180.0, laneTop = 246.0, fansTop = 294.0, fansHeight = 100.0

    private struct Scale {
        var low: Double
        var high: Double
        var fansTop: Double
    }

    private func scale(_ series: HistorySeries) -> Scale {
        let values = series.points.flatMap { [$0.average, $0.reading, $0.low, $0.high].compactMap(\.self) }
        let fans = series.points.flatMap(\.fans).max() ?? 0
        return Scale(
            low: min(60, ((values.min() ?? 60) / 10).rounded(.down) * 10), high: max(100, ((values.max() ?? 100) / 10).rounded(.up) * 10),
            fansTop: max(6000, (fans / 2000).rounded(.up) * 2000))
    }

    private func chipY(_ value: Double, _ s: Scale) -> Double { chipHeight * (1 - (value - s.low) / (s.high - s.low)) }
    private func fansY(_ value: Double, _ s: Scale) -> Double { fansHeight * (1 - value / s.fansTop) }
    /// Six colours; from the seventh fan on they come round again, dashed.
    private func fanColor(_ index: Int) -> Color { [t.fan1, t.fan2, t.process[2], t.process[3], t.process[0], t.process[4]][index % 6] }
    private func fanStroke(_ index: Int) -> StrokeStyle {
        index < 6 ? round : StrokeStyle(lineWidth: 2, lineCap: .butt, lineJoin: .round, dash: [5, 3])
    }

    private func band(_ level: Int, _ s: Scale) -> ClosedRange<Double> {
        let thresholds = model.curve.thresholds
        let low = level == 0 ? s.low : thresholds[level - 1]
        let high = level == thresholds.count ? s.high : thresholds[level]
        return low...max(low, high)
    }

    var body: some View {
        let built = cache.value(for: HistoryKey(range: range, rings: rings, memory: history, curve: model.curve, fans: model.fans.count, limits: model.limits)) {
            let series = HistorySeries.make(
                range: range, now: model.now, rings: rings, memory: history, fallbackCurve: model.curve, fans: model.fans.count,
                limits: model.limits)
            return Built(series: series, scale: scale(series))
        }
        let (series, s) = (built.series, built.scale)
        ZStack(alignment: .topLeading) {
            SegmentedBar(
                items: HistoryRange.allCases.map(\.label), selected: HistoryRange.allCases.firstIndex(of: range) ?? 0, t: t
            ) {
                range = HistoryRange.allCases[$0]
                hover.fraction = nil
            }
            .frame(width: width)
            header(String(localized: "Chip °C, \(range.title)"), chipLegend(series)).offset(y: 36)
            sleeps(series)
            chip(series, s)
            lane(series)
            fansHeader(series.fanCount).offset(y: 270)
            fans(series, s)
            axis(series.axis, series: series).offset(y: 400)
            legend.offset(y: 426)
            stats(series.stats).offset(y: 454)
            if !series.hasData {
                Text("No history for this range yet").font(.ui(11)).foregroundStyle(t.fg2)
                    .frame(width: plotWidth, height: chipHeight).offset(x: plotX, y: chipTop)
            }
            Color.clear.contentShape(Rectangle())
                .frame(width: plotWidth, height: fansTop + fansHeight - chipTop)
                .onContinuousHover { hover.move($0, width: plotWidth) }
                .offset(x: plotX, y: chipTop)
            HoverReader(hover) { fraction in
                if let selected = fraction.flatMap({ series.point(at: $0) }) { readout(selected, series, s) }
            }
        }
        .frame(width: width, height: 510, alignment: .topLeading)
    }

    private func chipLegend(_ series: HistorySeries) -> [(String, Color, Double)] {
        [(String(localized: "Average"), t.blue, 2),
         series.isRaw ? (String(localized: "Reading", comment: "The sensor's temperature now"), t.readLine, 2) : (String(localized: "Min–max"), t.bandFill, 8)]
    }

    private func x(_ point: HistoryPoint, _ series: HistorySeries) -> Double { series.fraction(point.time) * plotWidth }

    /// A line through the points that have a value, broken at the gaps.
    private func line(_ series: HistorySeries, _ y: (HistoryPoint) -> Double?) -> Path {
        var path = Path()
        var drawing = false
        for point in series.points {
            guard !point.isGap, let value = y(point) else {
                drawing = false
                continue
            }
            let position = CGPoint(x: x(point, series), y: value)
            if drawing { path.addLine(to: position) } else { path.move(to: position) }
            drawing = true
        }
        return path
    }

    /// The min–max band of the binned ranges.
    private func area(_ series: HistorySeries, _ s: Scale) -> Path {
        var path = Path()
        var run: [HistoryPoint] = []
        func flush() {
            guard let first = run.first else { return }
            path.move(to: CGPoint(x: x(first, series), y: chipY(first.high ?? 0, s)))
            for point in run.dropFirst() { path.addLine(to: CGPoint(x: x(point, series), y: chipY(point.high ?? 0, s))) }
            for point in run.reversed() { path.addLine(to: CGPoint(x: x(point, series), y: chipY(point.low ?? 0, s))) }
            path.closeSubpath()
            run = []
        }
        for point in series.points {
            if point.isGap || point.low == nil || point.high == nil { flush() } else { run.append(point) }
        }
        flush()
        return path
    }

    private func verticals(_ dates: [Date], _ series: HistorySeries, height: Double) -> Path {
        var path = Path()
        for date in dates {
            path.move(to: CGPoint(x: series.fraction(date) * plotWidth, y: 0))
            path.addLine(to: CGPoint(x: series.fraction(date) * plotWidth, y: height))
        }
        return path
    }

    private func horizontals(_ ys: [Double]) -> Path {
        var path = Path()
        for y in ys {
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: plotWidth, y: y))
        }
        return path
    }

    private var round: StrokeStyle { StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round) }

    private func sleeps(_ series: HistorySeries) -> some View {
        ForEach(series.sleeps.indices, id: \.self) { index in
            let span = series.sleeps[index]
            let width = max(1, (series.fraction(span.to) - series.fraction(span.from)) * plotWidth)
            t.sleep.frame(width: width, height: fansTop + fansHeight - chipTop)
                .overlay(alignment: .top) {
                    if width >= 12 { Image(systemName: "moon.fill").font(.system(size: 8)).foregroundStyle(t.sleepIcon).padding(.top, 6) }
                }
                .offset(x: plotX + series.fraction(span.from) * plotWidth, y: chipTop)
        }
    }

    @ViewBuilder private func chip(_ series: HistorySeries, _ s: Scale) -> some View {
        if series.isRaw, let level = model.level {
            t.bandTint
                .frame(width: plotWidth, height: max(0, chipY(band(level, s).lowerBound, s) - chipY(band(level, s).upperBound, s)))
                .offset(x: plotX, y: chipTop + chipY(band(level, s).upperBound, s))
        }
        ZStack(alignment: .topLeading) {
            horizontals(model.curve.thresholds.map { chipY($0, s) }).stroke(t.grid, lineWidth: 1)
            verticals(series.midnights, series, height: chipHeight).stroke(t.grid, lineWidth: 1)
            if series.isRaw {
                line(series) { $0.reading.map { chipY($0, s) } }
                    .stroke(t.readLine, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            } else {
                area(series, s).fill(t.bandFill)
            }
            line(series) { $0.average.map { chipY($0, s) } }.stroke(t.blue, style: round)
            if let last = series.points.last(where: { !$0.isGap && $0.average != nil }), let average = last.average {
                dot(t.blue, size: 6).position(x: x(last, series), y: chipY(average, s))
            }
        }
        .frame(width: plotWidth, height: chipHeight, alignment: .topLeading)
        .offset(x: plotX, y: chipTop)
        ForEach(model.curve.rpm.indices, id: \.self) { level in
            let current = level == model.level
            Text(model.curve.label(level))
                .font(.ui(10, current ? .semibold : .regular)).monospacedDigit()
                .foregroundStyle(current ? t.fg : t.fg2).fixedSize()
                .frame(width: 28, height: 12, alignment: .trailing)
                .offset(y: chipTop + chipY((band(level, s).lowerBound + band(level, s).upperBound) / 2, s) - 6)
        }
        ForEach(model.curve.thresholds, id: \.self) { threshold in
            tick(Format.degrees(threshold) + "°").offset(x: plotX + plotWidth + 6, y: chipTop + chipY(threshold, s) - 6)
        }
    }

    /// By hand as a blue stroke, profile changes as diamonds, max cooling as red triangles.
    private func lane(_ series: HistorySeries) -> some View {
        ZStack(alignment: .topLeading) {
            horizontals([7]).stroke(t.grid, lineWidth: 1)
            ForEach(series.manual.indices, id: \.self) { index in
                let from = series.fraction(series.manual[index].from) * plotWidth + 2
                let to = max(from, series.fraction(series.manual[index].to) * plotWidth - 2)
                Path { $0.move(to: CGPoint(x: from, y: 7)); $0.addLine(to: CGPoint(x: to, y: 7)) }
                    .stroke(t.manual, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            }
            ForEach(series.profileChanges, id: \.self) { date in
                let x = series.fraction(date) * plotWidth
                marker([CGPoint(x: x, y: 2.5), CGPoint(x: x + 4.5, y: 7), CGPoint(x: x, y: 11.5), CGPoint(x: x - 4.5, y: 7)], t.fg3)
            }
            ForEach(series.maxCooling, id: \.self) { date in
                let x = series.fraction(date) * plotWidth
                marker([CGPoint(x: x, y: 1.5), CGPoint(x: x + 5, y: 11), CGPoint(x: x - 5, y: 11)], t.red)
            }
        }
        .frame(width: plotWidth, height: 14, alignment: .topLeading)
        .offset(x: plotX, y: laneTop)
        .accessibilityHidden(true)
    }

    private func marker(_ corners: [CGPoint], _ color: Color) -> some View {
        let shape = Path { $0.addLines(corners); $0.closeSubpath() }
        return shape.fill(color).background(shape.stroke(t.panel, style: StrokeStyle(lineWidth: 2, lineJoin: .round)))
    }

    @ViewBuilder private func fans(_ series: HistorySeries, _ s: Scale) -> some View {
        let lines = Array(stride(from: 2000, through: s.fansTop, by: 2000))
        ZStack(alignment: .topLeading) {
            horizontals(lines.map { fansY($0, s) }).stroke(t.grid, lineWidth: 1)
            verticals(series.midnights, series, height: fansHeight).stroke(t.grid, lineWidth: 1)
            horizontals([fansHeight]).stroke(t.base, lineWidth: 1)
            ForEach(Array((0..<series.fanCount).reversed()), id: \.self) { fan in
                line(series) { $0.fans.indices.contains(fan) ? fansY($0.fans[fan], s) : nil }.stroke(fanColor(fan), style: fanStroke(fan))
            }
            if let last = series.points.last(where: { !$0.isGap && !$0.fans.isEmpty }) {
                ForEach(Array(last.fans.indices.reversed()), id: \.self) { fan in
                    dot(fanColor(fan), size: 6).position(x: x(last, series), y: fansY(last.fans[fan], s))
                }
            }
        }
        .frame(width: plotWidth, height: fansHeight, alignment: .topLeading)
        .offset(x: plotX, y: fansTop)
        ForEach([0] + lines, id: \.self) { value in
            tick(Format.rpm(value)).offset(x: plotX + plotWidth + 6, y: fansTop + fansY(value, s) - 6)
        }
    }

    private func axis(_ labels: [AxisLabel], series: HistorySeries) -> some View {
        AxisLabels(labels: labels, t: t) { plotX + series.fraction($0) * plotWidth }
    }

    /// One row of 388 pt: Italian needs 402 at the usual spacing and French 429, so the row tightens, then its text
    /// goes a point smaller (7/12).
    private var legend: some View {
        ViewThatFits(in: .horizontal) {
            legendRow(spacing: 14, size: 11)
            legendRow(spacing: 8, size: 11)
            legendRow(spacing: 8, size: 10)
        }
        .frame(width: width, height: 14, alignment: .leading)
    }

    private func legendRow(spacing: CGFloat, size: CGFloat) -> some View {
        HStack(spacing: spacing) {
            key("By hand", size) { Capsule().fill(t.manual).frame(width: 12, height: 4) }
            key("Max cooling", size) { Path { $0.addLines([CGPoint(x: 5, y: 0.8), CGPoint(x: 9.4, y: 9), CGPoint(x: 0.6, y: 9)]) }.fill(t.red).frame(width: 10, height: 10) }
            key("Profile change", size) {
                Path { $0.addLines([CGPoint(x: 5, y: 0.6), CGPoint(x: 9.4, y: 5), CGPoint(x: 5, y: 9.4), CGPoint(x: 0.6, y: 5)]) }
                    .fill(t.fg3).frame(width: 10, height: 10)
            }
            key("Asleep", size) {
                RoundedRectangle(cornerRadius: 2).fill(t.sleep).overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(t.sep, lineWidth: 0.5))
                    .frame(width: 10, height: 10)
            }
        }
        .fixedSize()
    }

    private func key(_ label: LocalizedStringKey, _ size: CGFloat, @ViewBuilder swatch: () -> some View) -> some View {
        HStack(spacing: 5) {
            swatch()
            Text(label).font(.ui(size)).foregroundStyle(t.fg2).fixedSize()
        }
    }

    private func stats(_ stats: [HistoryStat]) -> some View {
        VStack(spacing: 10) {
            t.sep.frame(height: 0.5)
            HStack(alignment: .top, spacing: 12) {
                ForEach(stats, id: \.label) { stat in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stat.label).font(.ui(11)).foregroundStyle(t.fg2)
                        Text(stat.value).font(.ui(13, .semibold)).monospacedDigit().foregroundStyle(t.fg)
                        Text(stat.detail.isEmpty ? "—" : stat.detail).font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2)
                    }
                    .lineLimit(1).fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(width: width)
    }

    /// A marker ringed with the panel's colour, so it stays readable over the lines.
    private func dot(_ color: Color, size: Double) -> some View {
        Circle().fill(color).frame(width: size, height: size).padding(2).background(t.panel, in: Circle())
            .allowsHitTesting(false)
    }

    private func tick(_ label: String) -> some View {
        Text(label).font(.ui(10)).monospacedDigit().foregroundStyle(t.fg3).fixedSize().frame(height: 12)
    }

    private func header(_ title: String, _ legend: [(String, Color, Double)]) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.ui(12, .semibold)).foregroundStyle(t.fg)
            Spacer(minLength: 0)
            ForEach(legend, id: \.0) { name, color, height in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: height / 4).fill(color).frame(width: 14, height: height)
                    Text(name).font(.ui(11)).foregroundStyle(t.fg2)
                }
            }
        }
        .frame(width: width, height: 18)
    }

    /// "Fan 1" and "Fan 2" as before; with more fans there is room for their numbers only.
    @ViewBuilder private func fansHeader(_ count: Int) -> some View {
        if count <= 2 {
            header(String(localized: "Fans, rpm"), (0..<2).map { (String(localized: "Fan \($0 + 1)"), fanColor($0), 2.0) })
        } else {
            HStack(spacing: 8) {
                Text("Fans, rpm").font(.ui(12, .semibold)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                ForEach(0..<count, id: \.self) { fan in
                    HStack(spacing: 3) {
                        Path { $0.move(to: CGPoint(x: 0, y: 1)); $0.addLine(to: CGPoint(x: 10, y: 1)) }
                            .stroke(fanColor(fan), style: fan < 6 ? StrokeStyle(lineWidth: 2, lineCap: .round) : StrokeStyle(lineWidth: 2, dash: [4, 2]))
                            .frame(width: 10, height: 2)
                        Text(verbatim: "\(fan + 1)").font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "Fan \(fan + 1)"))
                }
            }
            .frame(width: width, height: 18)
        }
    }

    private func title(_ point: HistoryPoint, _ series: HistorySeries) -> String {
        if let bucket = series.range.bucket {
            return series.range == .week
                ? Format.day(point.from) + ", " + Format.time(point.from) + "–" + Format.time(point.from.addingTimeInterval(bucket))
                : Format.dayTime(point.from)
        }
        let ago = Int(model.now.timeIntervalSince(point.time).rounded())
        guard ago > 0 else { return String(localized: "Now", comment: "The present moment") }
        let span = [ago >= 60 ? Format.minutes(ago / 60) : nil, ago % 60 > 0 ? Format.seconds(ago % 60) : nil].compactMap(\.self)
        return HistorySeries.ago(span.joined(separator: " "))
    }

    private func rows(_ point: HistoryPoint, _ series: HistorySeries) -> [(String, String, Color)] {
        func celsius(_ value: Double?) -> String { value.map { Format.temperature($0) + " °C" } ?? "—" }
        if point.isGap {
            let sleep = series.sleeps.first { $0.contains(point.time) }
            return [(sleep == nil ? String(localized: "No data") : String(localized: "Asleep"),
                     sleep.map { Format.time($0.from) + "–" + Format.time($0.to) } ?? "", t.fg3)]
        }
        var rows = [(String(localized: "Average"), celsius(point.average), t.blue)]
        if series.isRaw {
            rows.append((String(localized: "Reading", comment: "The sensor's temperature now"), celsius(point.reading), t.readLine))
        } else if let low = point.low, let high = point.high {
            rows.append((String(localized: "Min–max"), Format.temperature(low) + "–" + Format.temperature(high) + " °C", t.bandSwatch))
        }
        for fan in point.fans.indices { rows.append((String(localized: "Fan \(fan + 1)"), Format.rpm(point.fans[fan]), fanColor(fan))) }
        rows.append((point.controlLabel, point.control, point.controlKind == .maxCooling ? t.red : point.controlKind == .manual ? t.manual : t.fg3))
        return rows
    }

    @ViewBuilder private func readout(_ point: HistoryPoint, _ series: HistorySeries, _ s: Scale) -> some View {
        let position = x(point, series)
        let left = plotX + position
        Group {
            t.rule.frame(width: 1, height: fansTop + fansHeight - chipTop).offset(x: left, y: chipTop)
            if !point.isGap {
                if let average = point.average { dot(t.blue, size: 8).offset(x: left - 6, y: chipTop + chipY(average, s) - 6) }
                ForEach(Array(point.fans.indices.reversed()), id: \.self) { fan in
                    dot(fanColor(fan), size: 8).offset(x: left - 6, y: fansTop + fansY(point.fans[fan], s) - 6)
                }
            }
            Tooltip(title: title(point, series), rows: rows(point, series), t: t, width: Tooltip.historyWidth, wraps: true)
                .offset(x: position > plotWidth / 2 ? left - 12 - Tooltip.historyWidth : left + 12, y: 66)
        }
        .allowsHitTesting(false)
    }
}

/// The time labels under a plot: centred on their moment, the first and last flush with the plot's edges.
struct AxisLabels: View {
    let labels: [AxisLabel]
    let t: Theme
    let x: (Date) -> Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(labels, id: \.time) { label in
                Text(label.text).font(.ui(11, label.bold ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(label.bold ? t.fg : t.fg2).fixedSize()
                    .frame(width: 80, alignment: label.anchor == .leading ? .leading : label.anchor == .trailing ? .trailing : .center)
                    .offset(x: x(label.time) - (label.anchor == .leading ? 0 : label.anchor == .trailing ? 80 : 40))
            }
        }
        .frame(height: 14, alignment: .topLeading)
    }
}

/// The floating readout next to the pointer.
struct Tooltip: View {
    /// History's: as wide as it can be on either side of the pointer without leaving the chart (from the middle, 12 + 180
    /// reach the panel's edge), so an M1 Pro's "3,765–4,300 rpm" fits on one line by "Curve".
    static let historyWidth = 180.0
    let title: String
    let rows: [(String, String, Color)]
    let t: Theme
    var width = 172.0
    /// History's: a row whose label and value don't fit side by side puts the value under its label, right-aligned, so
    /// neither is cut ("Curva" and "3.765–4.300 giri/min" on an M1 Pro). Processes keeps one line a row.
    var wraps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.ui(11, .semibold)).monospacedDigit().foregroundStyle(t.fg)
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                if wraps {
                    ViewThatFits(in: .horizontal) {
                        line(row).frame(height: 14)
                        VStack(alignment: .trailing, spacing: 0) {
                            HStack(spacing: 6) {
                                swatch(row.2)
                                Text(row.0).foregroundStyle(t.fg2).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(height: 14)
                            value(row.1).frame(height: 14)
                        }
                    }
                    .font(.ui(11))
                } else {
                    line(row).font(.ui(11)).frame(height: 14)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: width)
        .background(t.tooltip, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(t.border, lineWidth: 0.5))
        .shadow(color: t.tipShadow, radius: 9, y: 6)
    }

    private func line(_ row: (String, String, Color)) -> some View {
        HStack(spacing: 6) {
            swatch(row.2)
            Text(row.0).foregroundStyle(t.fg2).lineLimit(1)
            Spacer(minLength: 0)
            value(row.1)
        }
    }

    private func swatch(_ color: Color) -> some View { Capsule().fill(color).frame(width: 8, height: 2) }

    private func value(_ text: String) -> some View {
        Text(text).fontWeight(.semibold).foregroundStyle(t.fg).monospacedDigit().fixedSize()
    }
}
