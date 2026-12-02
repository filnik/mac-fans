import Charts
import SwiftUI

/// The last ten minutes: chip temperature over the curve's bands, and the fans.
struct HistoryView: View {
    let model: PanelModel
    let history: History
    let t: Theme
    /// Where the pointer is across the plots, 0...1.
    @State var hover: Double?

    private struct Point: Identifiable {
        let id: Int
        let time: Date
        let value: Double
    }

    private let plotX = 34.0, plotWidth = 284.0
    private let chipTop = 24.0, chipHeight = 180.0, fansTop = 242.0, fansHeight = 100.0

    private var start: Date { model.now.addingTimeInterval(-History.window) }
    private var fanCount: Int { history.samples.map(\.fans.count).max() ?? 0 }

    private var chipDomain: ClosedRange<Double> {
        let values = history.samples.flatMap { [$0.average, $0.reading].compactMap(\.self) }
        let low = min(60, ((values.min() ?? 60) / 10).rounded(.down) * 10)
        let high = max(100, ((values.max() ?? 100) / 10).rounded(.up) * 10)
        return low...high
    }

    private var fansTopValue: Double {
        let highest = history.samples.flatMap(\.fans).max() ?? 0
        return max(6000, (highest / 2000).rounded(.up) * 2000)
    }

    private func x(_ time: Date) -> Double { time.timeIntervalSince(start) / History.window * plotWidth }
    private func chipY(_ value: Double) -> Double {
        chipHeight * (1 - (value - chipDomain.lowerBound) / (chipDomain.upperBound - chipDomain.lowerBound))
    }
    private func fansY(_ value: Double) -> Double { fansHeight * (1 - value / fansTopValue) }
    private func fanColor(_ index: Int) -> Color { index % 2 == 0 ? t.fan1 : t.fan2 }

    private func band(_ level: Int) -> ClosedRange<Double> {
        let thresholds = model.curve.thresholds
        let low = level == 0 ? chipDomain.lowerBound : thresholds[level - 1]
        let high = level == thresholds.count ? chipDomain.upperBound : thresholds[level]
        return low...max(low, high)
    }

    private func points(_ value: (HistorySample) -> Double?) -> [Point] {
        history.samples.enumerated().compactMap { index, sample in
            value(sample).map { Point(id: index, time: sample.time, value: $0) }
        }
    }

    var body: some View {
        let selected = hover.flatMap { history.nearest(to: start.addingTimeInterval($0 * History.window)) }
        ZStack(alignment: .topLeading) {
            header("Chip °C, last 10 min", [("Average", t.blue), ("Reading", t.readLine)])
            chipChart.frame(width: plotWidth, height: chipHeight).offset(x: plotX, y: chipTop)
            ForEach(model.curve.rpm.indices, id: \.self) { level in
                let current = level == model.level
                Text(model.curve.label(level))
                    .font(.ui(10, current ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(current ? t.fg : t.fg2).fixedSize()
                    .frame(width: 28, height: 12, alignment: .trailing)
                    .offset(y: chipTop + chipY((band(level).lowerBound + band(level).upperBound) / 2) - 6)
            }
            ForEach(model.curve.thresholds, id: \.self) { threshold in
                tick(Format.degrees(threshold) + "°").offset(x: 324, y: chipTop + chipY(threshold) - 6)
            }

            header("Fans, rpm", (0..<fanCount).map { ("Fan \($0 + 1)", fanColor($0)) }).offset(y: 218)
            fansChart.frame(width: plotWidth, height: fansHeight).offset(x: plotX, y: fansTop)
            ForEach(Array(stride(from: 0, through: fansTopValue, by: 2000)), id: \.self) { value in
                tick(Format.rpm(value)).offset(x: 324, y: fansTop + fansY(value) - 6)
            }

            Group {
                Text("10 min ago").offset(x: plotX)
                Text("5 min ago").frame(width: 80).offset(x: plotX + plotWidth / 2 - 40)
                Text("Now").frame(width: 40, alignment: .trailing).offset(x: plotX + plotWidth - 40)
            }
            .font(.ui(11)).foregroundStyle(t.fg2).offset(y: 348)

            endDots
            Color.clear.contentShape(Rectangle())
                .frame(width: plotWidth, height: fansTop + fansHeight - chipTop)
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location): hover = min(max(location.x / plotWidth, 0), 1)
                    case .ended: hover = nil
                    }
                }
                .offset(x: plotX, y: chipTop)
            if let selected { readout(selected) }
        }
        .frame(width: 348, height: 362, alignment: .topLeading)
    }

    private var chipChart: some View {
        Chart {
            if let level = model.level {
                RectangleMark(
                    xStart: .value("From", start), xEnd: .value("To", model.now),
                    yStart: .value("Low", band(level).lowerBound), yEnd: .value("High", band(level).upperBound)
                )
                .foregroundStyle(t.bandTint)
            }
            ForEach(model.curve.thresholds, id: \.self) { threshold in
                RuleMark(y: .value("Threshold", threshold)).foregroundStyle(t.grid).lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(points(\.reading)) { point in
                LineMark(x: .value("Time", point.time), y: .value("Reading", point.value), series: .value("Series", "Reading"))
                    .foregroundStyle(t.readLine)
                    .lineStyle(StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            }
            ForEach(points(\.average)) { point in
                LineMark(x: .value("Time", point.time), y: .value("Average", point.value), series: .value("Series", "Average"))
                    .foregroundStyle(t.blue)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
        .chartXScale(domain: start...model.now)
        .chartYScale(domain: chipDomain)
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
    }

    private var fansChart: some View {
        Chart {
            ForEach(Array(stride(from: 2000, through: fansTopValue, by: 2000)), id: \.self) { value in
                RuleMark(y: .value("rpm", value)).foregroundStyle(t.grid).lineStyle(StrokeStyle(lineWidth: 1))
            }
            RuleMark(y: .value("rpm", 0)).foregroundStyle(t.base).lineStyle(StrokeStyle(lineWidth: 1))
            ForEach(Array((0..<fanCount).reversed()), id: \.self) { fan in
                ForEach(points { $0.fans.indices.contains(fan) ? $0.fans[fan] : nil }) { point in
                    LineMark(x: .value("Time", point.time), y: .value("rpm", point.value), series: .value("Fan", fan))
                        .foregroundStyle(fanColor(fan))
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .chartXScale(domain: start...model.now)
        .chartYScale(domain: 0...fansTopValue)
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
    }

    @ViewBuilder private var endDots: some View {
        if let last = history.samples.last {
            if let average = last.average {
                dot(t.blue, size: 6).offset(x: plotX + x(last.time) - 5, y: chipTop + chipY(average) - 5)
            }
            ForEach(Array(last.fans.indices.reversed()), id: \.self) { fan in
                dot(fanColor(fan), size: 6).offset(x: plotX + x(last.time) - 5, y: fansTop + fansY(last.fans[fan]) - 5)
            }
        }
    }

    /// A marker ringed with the panel's colour, so it stays readable over the lines.
    private func dot(_ color: Color, size: Double) -> some View {
        Circle().fill(color).frame(width: size, height: size).padding(2).background(t.panel, in: Circle())
            .allowsHitTesting(false)
    }

    private func tick(_ label: String) -> some View {
        Text(label).font(.ui(10)).monospacedDigit().foregroundStyle(t.fg3).fixedSize().frame(height: 12)
    }

    private func header(_ title: String, _ legend: [(String, Color)]) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.ui(12, .semibold)).foregroundStyle(t.fg)
            Spacer(minLength: 0)
            ForEach(legend, id: \.0) { name, color in
                HStack(spacing: 5) {
                    Capsule().fill(color).frame(width: 14, height: 2)
                    Text(name).font(.ui(11)).foregroundStyle(t.fg2)
                }
            }
        }
        .frame(width: 348, height: 18)
    }

    private func agoText(_ sample: HistorySample) -> String {
        let ago = Int(model.now.timeIntervalSince(sample.time).rounded())
        guard ago > 0 else { return "Now" }
        let minutes = ago >= 60 ? "\(ago / 60) min " : ""
        let seconds = ago % 60 > 0 ? "\(ago % 60) s " : ""
        return minutes + seconds + "ago"
    }

    private func readoutRows(_ sample: HistorySample) -> [(String, String, Color)] {
        func celsius(_ value: Double?) -> String { value.map { Format.temperature($0) + " °C" } ?? "—" }
        var rows = [("Average", celsius(sample.average), t.blue), ("Reading", celsius(sample.reading), t.readLine)]
        for fan in sample.fans.indices { rows.append(("Fan \(fan + 1)", Format.rpm(sample.fans[fan]), fanColor(fan))) }
        var curve = "—"
        if let level = sample.level {
            curve = model.curve.label(level) + (model.curve.rpm[model.curve.clamped(level)] > 0 ? " rpm" : "")
        }
        rows.append(("Curve", curve, t.fg3))
        return rows
    }

    @ViewBuilder private func readout(_ sample: HistorySample) -> some View {
        let position = x(sample.time)
        let left = plotX + position
        let rows = readoutRows(sample)
        Group {
            t.rule.frame(width: 1, height: fansTop + fansHeight - chipTop).offset(x: left, y: chipTop)
            if let average = sample.average {
                dot(t.blue, size: 8).offset(x: left - 6, y: chipTop + chipY(average) - 6)
            }
            ForEach(Array(sample.fans.indices.reversed()), id: \.self) { fan in
                dot(fanColor(fan), size: 8).offset(x: left - 6, y: fansTop + fansY(sample.fans[fan]) - 6)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(agoText(sample)).font(.ui(11, .semibold)).foregroundStyle(t.fg)
                ForEach(rows, id: \.0) { label, value, color in
                    HStack(spacing: 6) {
                        Capsule().fill(color).frame(width: 8, height: 2)
                        Text(label).foregroundStyle(t.fg2)
                        Spacer(minLength: 0)
                        Text(value).foregroundStyle(t.fg).monospacedDigit()
                    }
                    .font(.ui(11)).frame(height: 14)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: 150)
            .background(t.tooltip, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: t.tipShadow, radius: 9, y: 6)
            .offset(x: position > plotWidth / 2 ? left - 162 : left + 12, y: 30)
        }
        .allowsHitTesting(false)
    }
}
