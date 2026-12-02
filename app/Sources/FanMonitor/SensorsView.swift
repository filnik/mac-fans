import SwiftUI

struct SensorsView: View {
    let model: PanelModel
    let t: Theme

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(model.sensors.count) chip sensors").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                Text(model.sensorsCaption).font(.ui(11)).foregroundStyle(t.fg2)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 10)
            columns {
                Text("Sensor")
            } bar: {
                HStack { Text("30"); Spacer(); Text("110") }.monospacedDigit()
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
                        columns {
                            Text(sensor.key).font(.key(12, weight))
                        } bar: {
                            GeometryReader { geometry in
                                let fraction = min(max(((sensor.value ?? 30) - 30) / 80, 0), 1)
                                Capsule().fill(t.track)
                                Capsule().fill(index == 0 ? t.blue : t.barGray).frame(width: geometry.size.width * fraction)
                            }
                            .frame(height: 4)
                        } value: {
                            Text(sensor.value.map(Format.temperature) ?? "—").font(.ui(12, weight)).monospacedDigit()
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
        @ViewBuilder name: () -> some View, @ViewBuilder bar: () -> some View, @ViewBuilder value: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            name().frame(width: 56, alignment: .leading)
            bar().frame(maxWidth: .infinity)
            value().frame(width: 56, alignment: .trailing)
        }
    }
}
