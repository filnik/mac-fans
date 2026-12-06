import SwiftUI

struct SensorsView: View {
    let model: PanelModel
    let t: Theme
    /// The chip whose names the sensors take; the preview renders choose one.
    var chip = SensorNames.current

    /// Room for the names only on a chip that has them.
    private var nameWidth: CGFloat {
        model.sensors.contains { SensorNames.name($0.key, chip: chip) != nil } ? 184 : 56
    }

    var body: some View {
        let nameWidth = nameWidth
        return VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(model.sensors.count) chip sensors").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                Text(model.sensorsCaption).font(.ui(11)).foregroundStyle(t.fg2)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 10)
            columns(nameWidth) {
                Text("Sensor")
            } bar: {
                HStack { Text(verbatim: "30"); Spacer(); Text(verbatim: "110") }.monospacedDigit()
            } value: {
                Text("Value °C")
            }
            .font(.ui(11)).foregroundStyle(t.fg2)
            .padding(.horizontal, 8)
            .padding(.bottom, 5)
            t.sep.frame(height: 0.5)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.sensors.enumerated()), id: \.element.key) { index, sensor in
                        let weight: Font.Weight = index == 0 ? .semibold : .regular
                        columns(nameWidth) {
                            if let name = SensorNames.name(sensor.key, chip: chip) {
                                // What it measures, then its key in smaller type.
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(name.text).font(.ui(12, weight)).lineLimit(1).minimumScaleFactor(0.85)
                                    Text(sensor.key).font(.key(10)).foregroundStyle(t.fg2).fixedSize()
                                }
                            } else {
                                Text(sensor.key).font(.key(12, weight))
                            }
                        } bar: {
                            GeometryReader { geometry in
                                let fraction = min(max(((sensor.value ?? 30) - 30) / 80, 0), 1)
                                Capsule().fill(t.track)
                                Capsule().fill(index == 0 ? t.blue : t.barGray).frame(width: geometry.size.width * fraction)
                            }
                            .frame(height: 4)
                        } value: {
                            Text(sensor.value.map { Format.temperature($0) } ?? "—").font(.ui(12, weight)).monospacedDigit()
                        }
                        .foregroundStyle(t.fg)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(index % 2 == 1 ? t.zebra : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 8)
            }
            .padding(.horizontal, -8)
        }
    }

    private func columns(
        _ nameWidth: CGFloat, @ViewBuilder name: () -> some View, @ViewBuilder bar: () -> some View, @ViewBuilder value: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            name().frame(width: nameWidth, alignment: .leading)
            bar().frame(maxWidth: .infinity)
            value().frame(width: 56, alignment: .trailing)
        }
    }
}
