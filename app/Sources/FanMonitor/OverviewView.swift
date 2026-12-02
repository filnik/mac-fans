import SwiftUI

struct OverviewView: View {
    let model: PanelModel
    let t: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            readings
            card
            curve
            fans
        }
    }

    private var readings: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(model.hero.value).font(.ui(34, .semibold)).tracking(-0.68).monospacedDigit().foregroundStyle(t.fg)
                    Text("°C").font(.ui(17, .medium)).foregroundStyle(t.fg2)
                }
                caption(model.hero)
            }
            Spacer(minLength: 0)
            if let side = model.side {
                VStack(alignment: .trailing, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(side.value).font(.ui(20, .medium)).monospacedDigit().foregroundStyle(t.fg)
                        Text("°C").font(.ui(13)).foregroundStyle(t.fg2)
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

    private var card: some View {
        let tone: (background: Color, icon: Color, title: Color) = switch model.card.tone {
        case .orange: (t.orangeTint, t.orange, t.fg)
        case .neutral: (t.neutralTint, t.neutralIcon, t.fg)
        case .red: (t.redTint, t.red, t.redText)
        case .amber: (t.amberTint, t.amber, t.fg)
        }
        let symbol = switch model.card.icon {
        case .fan: "fan"
        case .timer: "timer"
        case .alert: "exclamationmark.triangle"
        case .wake: "hourglass"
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
                Text(model.card.detail).font(.ui(12)).lineSpacing(1.5).foregroundStyle(t.fg2)
                    .fixedSize(horizontal: false, vertical: true)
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
        .padding(.vertical, 10)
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
        return VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Fan curve").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                Spacer()
                Text("rpm by 30 s average").font(.ui(11)).foregroundStyle(t.fg2)
            }
            VStack(spacing: 5) {
                HStack(spacing: 2) {
                    ForEach(ladder.labels.indices, id: \.self) { index in
                        Text(ladder.labels[index])
                            .font(.ui(11, index == ladder.level ? .semibold : .regular)).monospacedDigit()
                            .foregroundStyle(index == ladder.level ? t.fg : t.fg2)
                            .frame(maxWidth: .infinity)
                    }
                }
                HStack(spacing: 2) {
                    ForEach(ladder.labels.indices, id: \.self) { index in
                        Capsule().fill(index == ladder.level ? fill : t.track)
                            .overlay {
                                if index == ladder.level, ladder.style == .would {
                                    Capsule().strokeBorder(t.fg3, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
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
    }

    private var fans: some View {
        VStack(spacing: 0) {
            row(height: nil) {
                Text("Fan")
            } rpm: {
                Text("Min — \(Text("Current").fontWeight(.semibold).foregroundStyle(t.fg)) — Max rpm")
            } control: {
                Text("Control")
            }
            .font(.ui(11)).foregroundStyle(t.fg2)
            .padding(.bottom, 6)
            t.sep.frame(height: 0.5)
            ForEach(model.fans.indices, id: \.self) { index in
                let fan = model.fans[index]
                row(height: 40) {
                    Text(fan.name).font(.ui(13)).foregroundStyle(t.fg)
                } rpm: {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(fan.minimum).foregroundStyle(t.fg2).fixedSize().frame(width: 38, alignment: .trailing)
                        Text("—").foregroundStyle(t.fg3)
                        Text(fan.current).fontWeight(.bold).foregroundStyle(t.fg).fixedSize().frame(width: 42, alignment: .trailing)
                        Text("—").foregroundStyle(t.fg3)
                        Text(fan.maximum).foregroundStyle(t.fg2).fixedSize().frame(width: 38, alignment: .trailing)
                    }
                    .font(.ui(13)).monospacedDigit().lineLimit(1)
                } control: {
                    HStack(spacing: 7) {
                        Circle().fill(fan.dot == .orange ? t.orange : fan.dot == .red ? t.red : t.ladderGray)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(fan.control).font(.ui(13)).foregroundStyle(t.fg)
                            Text(fan.detail).font(.ui(11)).monospacedDigit().foregroundStyle(t.fg2)
                        }
                        .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
                if index < model.fans.count - 1 { t.sep.frame(height: 0.5) }
            }
        }
    }

    private func row(
        height: CGFloat?, @ViewBuilder name: () -> some View, @ViewBuilder rpm: () -> some View,
        @ViewBuilder control: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            name().frame(width: 44, alignment: .leading)
            rpm().frame(width: 164, alignment: .leading)
            control().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: height)
    }
}
