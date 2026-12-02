import Foundation

/// The menu bar item: plain while Apple is in control, orange while fancurve holds the fans, red at the safety maximum.
struct MenuBarState: Sendable, Equatable {
    enum Tone: Sendable { case plain, orange, red }
    var text: String
    var tone: Tone
    /// The small triangle shown while fancurve isn't running.
    var warning: Bool
    var accessibilityLabel: String

    static func make(status: FancurveStatus?, hottest: Double?) -> MenuBarState {
        func degrees(_ value: Double?) -> String { value.map { Format.degrees($0) + "°" } ?? "—°" }
        guard let status else { return MenuBarState(text: degrees(hottest), tone: .plain, warning: true, accessibilityLabel: "") }
        if status.reason == .sensors { return MenuBarState(text: "—°", tone: .red, warning: false, accessibilityLabel: "") }
        let measured = status.warming ? nil : status.average
        let text = degrees(measured ?? hottest ?? status.reading)
        if status.isSafetyMaximum { return MenuBarState(text: text, tone: .red, warning: false, accessibilityLabel: "") }
        let holds = status.state == .running && !status.warming && status.level >= 1 && !status.appleIsHigher
        return MenuBarState(text: text, tone: holds ? .orange : .plain, warning: false, accessibilityLabel: "")
    }
}

struct StatusCard: Sendable, Equatable {
    enum Tone: Sendable { case orange, neutral, red, amber }
    enum Icon: Sendable { case fan, timer, alert, wake }
    var tone: Tone
    var icon: Icon
    var title: String
    var detail: String
    /// Readings taken so far while measuring, out of `FancurveStatus.warmTarget`.
    var dots: Int?
}

struct Ladder: Sendable, Equatable {
    enum Style: Sendable { case orange, red, neutral, would }
    var labels: [String]
    var ticks: [String]
    var level: Int?
    var style: Style
    /// Where the marker sits, 0...1 across the ladder.
    var needle: Double?

    static func position(of temperature: Double, on curve: Curve) -> Double {
        let lower = [40] + curve.thresholds
        let upper = curve.thresholds + [curve.thresholds[curve.thresholds.count - 1] + 12]
        let index = min(curve.level(for: temperature), upper.count - 1)
        let fraction = (temperature - lower[index]) / (upper[index] - lower[index])
        return (Double(index) + min(max(fraction, 0.06), 0.94)) / Double(upper.count)
    }
}

struct FanRow: Sendable, Equatable {
    enum Dot: Sendable { case orange, red, gray }
    var name: String
    var minimum: String
    var current: String
    var maximum: String
    var control: String
    var detail: String
    var dot: Dot
}

struct ReadingLabel: Sendable, Equatable {
    var value: String
    var label: String
    var key: String?
}

struct PanelModel: Sendable, Equatable {
    var now: Date
    var menu: MenuBarState
    var hero: ReadingLabel
    var side: ReadingLabel?
    var card: StatusCard
    var ladder: Ladder
    var fans: [FanRow]
    var footer: String
    var footerIsWarning: Bool
    var sensors: [SensorReading]
    var sensorsCaption: String
    var curve: Curve
    /// The band highlighted in History, nil while fancurve isn't running.
    var level: Int?

    static let empty = make(status: nil, smc: SMCSample(), fallbackCurve: .standard, now: .now)

    static func make(status: FancurveStatus?, smc: SMCSample, fallbackCurve: Curve, now: Date) -> PanelModel {
        let curve = status?.curve ?? fallbackCurve
        let hottest = smc.hottest
        var menu = MenuBarState.make(status: status, hottest: hottest?.value)
        let hottestNow = ReadingLabel(
            value: (hottest?.value ?? status?.reading).map(Format.temperature) ?? "—",
            label: "Hottest now on", key: hottest?.key ?? status?.sensor)
        var hero = hottestNow
        var side: ReadingLabel?
        var ladder = Ladder(
            labels: curve.rpm.indices.map(curve.label), ticks: curve.thresholds.map { Format.degrees($0) + "°" },
            level: nil, style: .neutral, needle: nil)
        let card: StatusCard
        var footer = "fancurve isn’t running"
        var caption = "Hottest first; the top one is fancurve’s reading"
        var level: Int?

        if let status {
            let applied = curve.clamped(status.level)
            let age = max(0, Int((now.timeIntervalSince1970 - status.updated).rounded()))
            level = applied
            ladder.level = applied
            footer = "fancurve running, last reading \(age) s ago"
            if let average = status.average, !status.warming {
                hero = ReadingLabel(value: Format.temperature(average), label: "Average, last 30 s", key: nil)
                ladder.needle = Ladder.position(of: average, on: curve)
                if let reading = status.reading ?? hottest?.value, let key = status.reading == nil ? hottest?.key : status.sensor {
                    side = ReadingLabel(value: Format.temperature(reading), label: "Now on", key: key)
                }
            }

            if status.reason == .sensors {
                let silent = status.failedReadings * 5
                hero = ReadingLabel(value: "—", label: "No reading for \(silent) s", key: nil)
                side = nil
                ladder.needle = nil
                ladder.level = curve.topLevel
                ladder.style = .red
                level = curve.topLevel
                footer = "fancurve running, last good reading \(silent) s ago"
                caption = "Not answering for \(silent) s"
                card = StatusCard(
                    tone: .red, icon: .alert, title: "Sensors not answering: fans at maximum",
                    detail: "\(status.failedReadings) readings in a row failed. Maximum until the sensors answer again.")
            } else if status.isSafetyMaximum {
                ladder.style = .red
                card = StatusCard(
                    tone: .red, icon: .alert, title: "Emergency: fans at maximum",
                    detail: "The chip read \(Format.degrees(curve.emergencyOn)) °C or more twice in a row. "
                        + "Maximum until it reads below \(Format.degrees(curve.emergencyOff)) °C.")
            } else if status.warming {
                hero = hottestNow
                side = nil
                ladder.needle = nil
                footer = "fancurve running, reading every second"
                card = StatusCard(
                    tone: .neutral, icon: .wake, title: "Measuring after wake",
                    detail: "\(FancurveStatus.warmTarget) readings, 1 s apart. Then fancurve sets the fans from their average.",
                    dots: min(max(status.warmReadings, 0), FancurveStatus.warmTarget))
            } else if applied == 0 || status.state == .asleep {
                ladder.level = 0
                level = 0
                let stopped = !smc.fans.isEmpty && smc.fans.allSatisfy { $0.current < 1 }
                card = StatusCard(
                    tone: .neutral, icon: .fan,
                    title: stopped ? "Apple controls the fans. They are stopped." : "Apple controls the fans.",
                    detail: "fancurve takes over when the average reaches \(Format.degrees(curve.thresholds[0])) °C.")
            } else if status.appleIsHigher {
                card = StatusCard(
                    tone: .neutral, icon: .fan, title: "Apple is spinning the fans faster",
                    detail: "The curve asks for \(speed(curve.rpm[applied])). fancurve never goes below Apple, so Apple keeps them.")
            } else if let downIn = status.downIn {
                let left = max(0, downIn - (now.timeIntervalSince1970 - status.updated))
                let below = Format.degrees(curve.thresholds[applied - 1] - curve.hysteresis)
                let destination = (status.downToRpm ?? 0) > 0 ? "Down to \(speed(status.downToRpm ?? 0))" : "Back to Apple"
                ladder.style = .orange
                card = StatusCard(
                    tone: .orange, icon: .timer, title: "\(destination) in \(Format.clock(left))",
                    detail: "The average has been below \(below) °C for \(Format.clock(curve.hold - left)). "
                        + "If it stays there, the fans slow down.")
            } else {
                let below = Format.degrees(curve.thresholds[applied - 1] - curve.hysteresis)
                let band = applied == curve.topLevel
                    ? "Above \(Format.degrees(curve.thresholds[applied - 1])) °C."
                    : "Band \(Format.degrees(curve.thresholds[applied - 1]))–\(Format.degrees(curve.thresholds[applied])) °C."
                ladder.style = .orange
                card = StatusCard(
                    tone: .orange, icon: .fan, title: "fancurve holds the fans at \(speed(curve.rpm[applied]))",
                    detail: "\(band) The fans slow down after \(Format.duration(curve.hold)) below \(below) °C.")
            }
        } else {
            let would = hottest.map { curve.level(for: $0.value) }
            let owner = smc.fans.contains(where: \.isManual) ? "The fans are set manually." : "Apple controls the fans."
            ladder.level = would
            ladder.style = .would
            ladder.needle = hottest.map { Ladder.position(of: $0.value, on: curve) }
            card = StatusCard(
                tone: .amber, icon: .alert, title: "fancurve isn’t running",
                detail: would.map { $0 > 0 ? "\(owner) fancurve would run them at \(speed(curve.rpm[$0]))." : owner } ?? owner)
        }

        menu.accessibilityLabel = "Chip \(menu.text). \(card.title)"
        return PanelModel(
            now: now, menu: menu, hero: hero, side: side, card: card, ladder: ladder,
            fans: smc.fans.enumerated().map { fanRow($0.offset, $0.element, status: status) },
            footer: footer, footerIsWarning: status == nil,
            sensors: smc.sensors, sensorsCaption: caption, curve: curve, level: level)
    }

    /// "4,000 rpm", or "maximum" for the top of the curve.
    private static func speed(_ rpm: Double) -> String { rpm < 0 ? "maximum" : "\(Format.rpm(rpm)) rpm" }

    private static func fanRow(_ index: Int, _ fan: FanReading, status: FancurveStatus?) -> FanRow {
        var row = FanRow(
            name: "Fan \(index + 1)", minimum: Format.rpm(fan.minimum), current: Format.rpm(fan.current),
            maximum: Format.rpm(fan.maximum), control: "Apple", detail: "automatic", dot: .gray)
        let file = status.flatMap { $0.fans.indices.contains(index) ? $0.fans[index] : nil }
        if let status, fan.isManual {
            let maximum = status.isSafetyMaximum || status.targetRpm < 0
            row.control = "fancurve"
            row.detail = file?.error == true ? "write failed" : maximum ? "maximum" : "curve \(Format.rpm(status.targetRpm))"
            row.dot = status.isSafetyMaximum ? .red : .orange
        } else if fan.isManual {
            row.control = "Manual"
            row.detail = "target \(Format.rpm(fan.target))"
        } else if file?.byApple == true {
            row.detail = "higher than curve"
        }
        return row
    }
}
