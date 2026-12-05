import Foundation

/// The menu bar item: plain while Apple is in control, orange while fancurve holds the fans, blue with a hand in
/// manual mode, red at the safety maximum.
struct MenuBarState: Sendable, Equatable {
    enum Tone: Sendable { case plain, orange, red, blue }
    var text: String
    var tone: Tone
    /// The small triangle shown while fancurve isn't running.
    var warning: Bool
    var accessibilityLabel: String
    var hand = false

    static func make(status: FancurveStatus?, hottest: Double?) -> MenuBarState {
        func degrees(_ value: Double?) -> String { value.map { Format.degrees($0) + "°" } ?? "—°" }
        guard let status else { return MenuBarState(text: degrees(hottest), tone: .plain, warning: true, accessibilityLabel: "") }
        if status.reason == .sensors { return MenuBarState(text: "—°", tone: .red, warning: false, accessibilityLabel: "") }
        let measured = status.warming ? nil : status.average
        let text = degrees(measured ?? hottest ?? status.reading)
        if status.isSafetyMaximum { return MenuBarState(text: text, tone: .red, warning: false, accessibilityLabel: "") }
        if status.manual != nil { return MenuBarState(text: text, tone: .blue, warning: false, accessibilityLabel: "", hand: true) }
        let holds = status.state == .running && !status.warming && status.level >= 1 && !status.appleIsHigher
            && status.profileRunsFans
        return MenuBarState(text: text, tone: holds ? .orange : .plain, warning: false, accessibilityLabel: "")
    }
}

struct StatusCard: Sendable, Equatable {
    enum Tone: Sendable { case orange, neutral, red, amber, blue }
    enum Icon: Sendable { case fan, timer, alert, wake, hand }
    var tone: Tone
    var icon: Icon
    var title: String
    var detail: String
    /// Readings taken so far while measuring, out of `FancurveStatus.warmTarget`.
    var dots: Int?
    /// "Back to Moderate", in manual mode.
    var button: String?
}

/// The Profile row of Overview and what its menu needs.
struct ProfileRow: Sendable, Equatable {
    var selected: Profile
    /// "Power adapter" or "Battery"; nil when the daemon does not say.
    var source: String?
    var onBattery = false
    /// Manual mode detaches the profile.
    var paused = false
    var disabled = false
    /// Shown in place of the curve for the profiles that leave the fans to macOS.
    var text: String?
    /// "On battery: Apple", next to Settings… in the menu.
    var other = ""
}

/// The By hand slider.
struct HandControl: Sendable, Equatable {
    enum Tone: Sendable { case blue, orange, red, gray }
    /// The manual value, or in automatic where the fans are in their range.
    var percent: Int
    var isManual = false
    var enabled = true
    var tone = Tone.gray
    var caption = ""
    var duration = ManualDuration.untilSwitchBack
    /// "Back at 15:18"
    var until = ""
    /// When the running timer ends.
    var ends: Date?

    /// What moving the slider asks for: the time left on a running timer, so the move does not restart it.
    func timer(now: Date) -> ManualTimer {
        guard isManual, let ends else { return .choice(duration) }
        return .remaining(Int(min(max(ends.timeIntervalSince(now).rounded(.up), 1), 86_400)))
    }

    /// The slider stops showing a value it sent once the status shows that manual value.
    func confirms(_ pending: Int) -> Bool { isManual && percent == pending }
}

/// How long a manual request lasts.
enum ManualTimer: Sendable, Equatable {
    case choice(ManualDuration)
    case remaining(Int)

    /// What the daemon takes: 0 for no timer, otherwise 1...86400.
    var seconds: Int {
        switch self {
        case .choice(let duration): duration.rawValue
        case .remaining(let seconds): min(max(seconds, 1), 86_400)
        }
    }
}

enum EnergyModeError {
    /// What the status file's `energy_mode.error` means, in words (PROTOCOL.md lists the strings).
    static func message(_ error: String) -> String {
        if error.hasPrefix("powermode "), error.contains(" not in effect on ") { return "macOS did not apply the energy mode." }
        if error.hasPrefix("no powermode for ") { return "This Mac does not report an energy mode for this power source." }
        if error == "pmset -g custom failed" || error == "pmset timed out" { return "Could not read or change the energy mode (pmset)." }
        if error == "cannot save settings" { return "fancurve could not save its settings." }
        return "Energy mode: \(error)"
    }
}

struct SettingsModel: Sendable, Equatable {
    var ac = Profile.moderate
    var battery = Profile.moderate
    var keepAwake = true
    var link = DaemonLink.notRunning
    var energyError: String?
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
    enum Dot: Sendable { case orange, red, gray, blue }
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
    /// The band highlighted in History, nil while fancurve isn't running or leaves the fans to Apple.
    var level: Int?
    var profile = ProfileRow(selected: .moderate)
    var hand = HandControl(percent: 0)
    var settings = SettingsModel()
    var link = DaemonLink.notRunning
    /// fancurve holds the "chip is hot" sleep assertion.
    var keepingAwake = false
    var source: StatusV2.PowerSource?

    static let empty = make(status: nil, smc: SMCSample(), fallbackCurve: .standard, now: .now)

    /// `manualEnded`: when max cooling last turned manual mode off, as the app saw it in the events.
    static func make(
        status: FancurveStatus?, smc: SMCSample, fallbackCurve: Curve, now: Date, manualEnded: Date? = nil,
        lastDuration: ManualDuration = .untilSwitchBack, calendar: Calendar = .current
    ) -> PanelModel {
        let v2 = status?.v2
        let active = v2?.profile ?? .moderate
        let runsFans = status?.profileRunsFans ?? true
        let curve = status?.curve ?? (v2 == nil ? fallbackCurve : Profile.moderate.curve ?? fallbackCurve)
        let link: DaemonLink = status == nil ? .notRunning : v2 == nil ? .outdated : .ready
        let manual = status?.isSafetyMaximum == true ? nil : status?.manual
        var profile = ProfileRow(selected: active, disabled: link != .ready)
        var hand = HandControl(percent: ManualSpeed.percent(of: smc.fans), enabled: link == .ready, caption: link.reason ?? "")
        if let v2 {
            profile.source = v2.powerSource == .battery ? "Battery" : "Power adapter"
            profile.onBattery = v2.powerSource == .battery
            profile.other = v2.powerSource == .battery
                ? "On power adapter: \(v2.profileAc.name)" : "On battery: \(v2.profileBattery.name)"
            // in manuale cambia solo chi muove le ventole: la modalità energetica del profilo resta
            let paused = runsFans ? active.name : "Apple's fan control"
            let stays = active == .lowPower ? " Low Power Mode stays on." : active == .highPower ? " High Power Mode stays on." : ""
            hand.caption = "Drag to set both fans yourself. \(paused) pauses until you switch back.\(stays)"
            if !runsFans { profile.text = active.body }
        }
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
        var card: StatusCard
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
                hero = ReadingLabel(value: Format.temperature(average), label: "Average, last \(active.averageSeconds) s", key: nil)
                ladder.needle = Ladder.position(of: average, on: curve)
                if let reading = status.reading ?? hottest?.value, let key = status.reading == nil ? hottest?.key : status.sensor {
                    side = ReadingLabel(value: Format.temperature(reading), label: "Now on", key: key)
                }
            }

            // The safety cards say the fans are at maximum only if fancurve could set them.
            let fans = status.fans.contains(where: \.error) ? "fan write failed" : nil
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
                hand.enabled = false
                hand.tone = .red
                if link == .ready { hand.caption = "Not available while the sensors don’t answer." }
                card = StatusCard(
                    tone: .red, icon: .alert, title: "Sensors not answering: " + (fans ?? "fans at maximum"),
                    detail: "\(status.failedReadings) readings in a row failed. Maximum until the sensors answer again.")
            } else if status.isSafetyMaximum {
                let on = Format.degrees(curve.emergencyOn), off = Format.degrees(curve.emergencyOff)
                let ended = v2?.event.flatMap { $0.type == StatusV2.Event.manualOffMaxCooling ? Date(timeIntervalSince1970: $0.time) : nil }
                    ?? manualEnded
                ladder.style = .red
                ladder.level = curve.topLevel
                level = curve.topLevel
                hand.enabled = false
                hand.tone = .red
                if link == .ready {
                    hand.caption = ended.map {
                        "Turned off at \(Format.time($0, calendar)) by max cooling. You can take over again once the chip reads below \(off) °C."
                    } ?? "Not available while the chip is at \(on) °C or more. Back once it reads below \(off) °C."
                }
                card = StatusCard(
                    tone: .red, icon: .alert, title: "Max cooling: " + (fans ?? "fans at full speed"),
                    detail: ended == nil
                        ? "The chip read \(on) °C or more twice in a row. Full speed until it reads below \(off) °C."
                        : "The chip read \(on) °C or more twice in a row, so manual mode is off. "
                            + "Full speed until it reads below \(off) °C, then \(active.name).")
            } else if status.warming {
                hero = hottestNow
                side = nil
                ladder.needle = nil
                footer = "fancurve running, reading every second"
                card = StatusCard(
                    tone: .neutral, icon: .wake, title: "Measuring after wake",
                    detail: "\(FancurveStatus.warmTarget) readings, 1 s apart. Then fancurve sets the fans from their average.",
                    dots: min(max(status.warmReadings, 0), FancurveStatus.warmTarget))
            } else if let manual {
                let left = manual.until.map { max(0, $0 - now.timeIntervalSince1970) }
                ladder.style = .would
                ladder.level = status.average.map { curve.level(for: $0) } ?? applied
                level = nil
                profile.paused = true
                hand.isManual = true
                hand.percent = manual.percent
                hand.tone = .blue
                hand.duration = left.map { lastDuration == .untilSwitchBack ? ManualDuration.covering($0) : lastDuration } ?? .untilSwitchBack
                hand.until = manual.until.map { "Back at " + Format.time(Date(timeIntervalSince1970: $0), calendar) } ?? ""
                hand.ends = manual.until.map { Date(timeIntervalSince1970: $0) }
                card = StatusCard(
                    tone: .blue, icon: .hand, title: "Manual: both fans at \(manual.percent)%",
                    detail: (left.map { "\(active.name) comes back in \(Format.countdown($0))." }
                        ?? "\(active.name) is paused until you switch back.")
                        + " Max cooling at \(Format.degrees(curve.emergencyOn)) °C turns manual mode off.",
                    button: "Back to \(active.name)")
            } else if status.fans.isEmpty, smc.fans.isEmpty {
                // A Mac without fans (MacBook Air): fancurve stays up for the sensors, the history and the processes.
                level = nil
                card = StatusCard(
                    tone: .neutral, icon: .fan, title: "This Mac has no fans",
                    detail: "fancurve records temperatures and processes. The profiles only change the energy mode.")
            } else if !runsFans, let v2 {
                let stopped = !smc.fans.isEmpty && smc.fans.allSatisfy { $0.current < 1 }
                let nearMaximum = !smc.fans.isEmpty && smc.fans.allSatisfy { $0.current >= $0.maximum * 0.9 }
                let would = status.average.map { curve.level(for: $0) } ?? 0
                // The profile text says what went wrong; the card only stops saying the mode is on.
                let refused = active.powermode.map { v2.energyMode?.refused($0, on: v2.powerSource) == true } ?? false
                var detail: String
                switch active {
                case .lowPower where !refused:
                    detail = stopped ? "Low Power Mode is on. The Mac runs slower and stays cool with the fans off."
                        : "Low Power Mode is on. The Mac runs slower and cooler."
                case .highPower where !refused:
                    detail = nearMaximum ? "High Power Mode is on. The Mac runs faster and hotter, so Apple has the fans near maximum."
                        : "High Power Mode is on. The Mac runs faster and hotter."
                default:
                    detail = "This profile leaves them to macOS."
                        + (would > 0 ? " \(Profile.moderate.name) would run them at \(speed(curve.rpm[would]))." : "")
                }
                if v2.powerSource == .battery, v2.profileAc != active {
                    detail = "On battery the profile is \(active.name). \(v2.profileAc.name) comes back when you plug in."
                    profile.text = String(active.body.prefix { $0 != "." }) + ". On power adapter the profile is \(v2.profileAc.name)."
                }
                if let error = v2.energyMode?.error { profile.text = EnergyModeError.message(error) }
                level = nil
                card = StatusCard(
                    tone: .neutral, icon: .fan, title: stopped ? "Apple controls the fans. They are stopped." : "Apple controls the fans.",
                    detail: detail)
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
                    detail: "The average has been below \(below) °C for \(Format.clock((status.downHold ?? curve.hold) - left)). "
                        + "If it stays there, the fans slow down.")
            } else {
                let below = Format.degrees(curve.thresholds[applied - 1] - curve.hysteresis)
                let band = applied == curve.topLevel
                    ? "Above \(Format.degrees(curve.thresholds[applied - 1])) °C."
                    : "Band \(Format.degrees(curve.thresholds[applied - 1]))–\(Format.degrees(curve.thresholds[applied])) °C."
                ladder.style = .orange
                card = StatusCard(
                    tone: .orange, icon: .fan, title: "fancurve holds the fans at \(speed(curve.rpm[applied]))",
                    detail: "\(band) The fans slow down after \(Format.duration(curve.hold)) below \(below) °C"
                        + (curve.holdFar.map { ", or \(Format.duration($0)) after a big drop." } ?? "."))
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

        if status?.manualSuspended == true { card.detail += " Manual resumes when the Mac wakes up fully." }
        if hand.tone == .gray, card.tone == .orange { hand.tone = .orange }
        menu.accessibilityLabel = "Chip \(menu.text). \(card.title)"
        return PanelModel(
            now: now, menu: menu, hero: hero, side: side, card: card, ladder: ladder,
            fans: smc.fans.enumerated().map { fanRow($0.offset, $0.element, status: status, manual: manual != nil) },
            footer: footer, footerIsWarning: status == nil,
            sensors: smc.sensors, sensorsCaption: caption, curve: curve, level: level, profile: profile, hand: hand,
            settings: SettingsModel(
                ac: v2?.profileAc ?? .moderate, battery: v2?.profileBattery ?? .moderate, keepAwake: v2?.keepAwake.enabled ?? true,
                link: link, energyError: v2?.energyMode?.error.map(EnergyModeError.message)),
            link: link, keepingAwake: v2?.keepAwake.active == true, source: v2?.powerSource)
    }

    /// "4,000 rpm", or "maximum" for the top of the curve.
    private static func speed(_ rpm: Double) -> String { rpm < 0 ? "maximum" : "\(Format.rpm(rpm)) rpm" }

    /// The SMC accelerates a fan gradually (from standstill to full speed takes about 8 s), so right after a new
    /// target the fan is still far below it: say so instead of looking as if nothing happened.
    static func spinningUp(_ fan: FanReading) -> Bool {
        fan.isManual && fan.target - fan.current > max(300, fan.target * 0.1)
    }

    private static func fanRow(_ index: Int, _ fan: FanReading, status: FancurveStatus?, manual: Bool) -> FanRow {
        var row = FanRow(
            name: "Fan \(index + 1)", minimum: Format.rpm(fan.minimum), current: Format.rpm(fan.current),
            maximum: Format.rpm(fan.maximum), control: "Apple", detail: "automatic", dot: .gray)
        let file = status.flatMap { $0.fans.indices.contains(index) ? $0.fans[index] : nil }
        if manual, fan.isManual {
            row.control = "Manual"
            row.detail = file?.error == true ? "write failed" : spinningUp(fan) ? "spinning up…" : "target \(Format.rpm(fan.target))"
            row.dot = .blue
        } else if let status, fan.isManual {
            let maximum = status.isSafetyMaximum || status.targetRpm < 0
            row.control = "fancurve"
            row.detail = file?.error == true ? "write failed"
                : spinningUp(fan) ? "spinning up…" : maximum ? "maximum" : "curve \(Format.rpm(status.targetRpm))"
            row.dot = status.isSafetyMaximum ? .red : .orange
        } else if fan.isManual {
            row.control = "Manual"
            row.detail = "target \(Format.rpm(fan.target))"
        } else if file?.error == true {
            // After a write that failed fancurve gives the fan back to Apple: the failure must still show.
            row.detail = "write failed"
        } else if file?.byApple == true, status?.profileRunsFans == true {
            row.detail = "higher than curve"
        }
        return row
    }
}
