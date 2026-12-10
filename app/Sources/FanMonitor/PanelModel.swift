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
    /// A call waits for an answer: a small "1" next to the temperature.
    var badge = false
    /// Quiet is on, for a call or until turned off: a tortoise beside the temperature, in the place of the hand.
    var quiet = false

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
    enum Icon: Sendable { case fan, timer, alert, wake, hand, call }
    enum Action: Sendable { case backToProfile, endQuiet }
    var tone: Tone
    var icon: Icon
    var title: String
    var detail: String
    /// Readings taken so far while measuring, out of `FancurveStatus.warmTarget`.
    var dots: Int?
    /// "Back to Moderate", in manual mode.
    var button: String?
    /// fancurve isn't running or a fan write failed: the card offers the problem report.
    var report = false
    /// What the button does.
    var action = Action.backToProfile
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
    /// Shown in place of the curve when Apple controls the fans.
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

/// Quiet Fans, the switch under By hand: the call's quiet, turned on and off by hand.
struct QuietControl: Sendable, Equatable {
    /// Quiet asked by this app, or held by fancurve, from a call or by hand.
    var on = false
    var enabled = false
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
        if error.hasPrefix("powermode "), error.contains(" not in effect on ") { return String(localized: "macOS did not apply the energy mode.") }
        if error.hasPrefix("no powermode for ") { return String(localized: "This Mac does not report an energy mode for this power source.") }
        if error.hasPrefix("no high power on ") { return String(localized: "This Mac has no High Power Mode.") }
        if error == "pmset -g custom failed" || error == "pmset failed" || error == "pmset timed out" {
            return String(localized: "Could not read or change the energy mode (pmset).")
        }
        if error == "cannot save settings" { return String(localized: "fancurve could not save its settings.") }
        return String(localized: "Energy mode: \(error)", comment: "An energy-mode error the app has no words for: the daemon's English code")
    }

    /// The footer's words when fancurve refuses `energy-mode` because macOS reports no mode there, or because this Mac has
    /// no High Power (only an app or a hand that offers it sends one); nil for any other failure.
    static func notice(for error: any Error) -> String? {
        guard case DaemonClient.Failure.refused(let reason) = error else { return nil }
        switch reason {
        case "no powermode": return message("no powermode for ")
        case "no high power": return message("no high power on ")
        default: return nil
        }
    }
}

/// macOS's energy mode for one power source, in the Energy mode section of Settings.
struct EnergyRow: Sendable, Equatable {
    var source: StatusV2.PowerSource
    /// The mode in effect: 0 Automatic, 1 Low Power, 2 High Power; nil when macOS reports none for this source.
    var mode: Int?
    /// What the menu ticks: the mode in effect, the user's choice, or the one that comes back after a call.
    var choice: Int?
    /// Who holds the mode, or whose it is, and what comes back afterwards.
    var caption: String?
    /// What the menu offers: Automatic and Low Power, and High Power unless fancurve says the source has none
    /// (`energy_high_power`); all three with a fancurve that does not say.
    var modes = [0, 1, 2]

    /// Apple's own names, as in System Settings › Battery.
    static func name(_ mode: Int) -> String {
        mode == 1 ? String(localized: "Low Power") : mode == 2 ? String(localized: "High Power")
            : String(localized: "Automatic", comment: "Apple's energy mode, as in System Settings › Battery")
    }

    static func make(_ source: StatusV2.PowerSource, _ v2: StatusV2) -> EnergyRow {
        let mode = v2.energyMode?.mode(on: source)
        var row = EnergyRow(source: source, mode: mode, choice: mode)
        if v2.energyHighPower?.has(on: source) == false { row.modes = [0, 1] }
        if let owner = v2.energyOverride?.owner(of: source) {
            row.choice = owner.choice ?? owner.after
            let after = name(owner.after)
            // A mode is claimed only once macOS reports it on this source: until then the applying or error text speaks.
            if owner.mode != 1 {
                if mode == 0 { row.caption = String(localized: "Automatic for the call. \(after) when it ends.") }
            } else if mode == 1 {
                row.caption = String(localized: "Low Power for the call. \(after) when it ends.")
            }
        }
        if let target = v2.energyModePending?.mode(on: source) {
            if v2.energyOverride?.owner(of: source) == nil { row.choice = target }
            row.caption = String(localized: "Applying \(name(target))…")
        }
        return row
    }
}

struct SettingsModel: Sendable, Equatable {
    var ac = Profile.moderate
    var battery = Profile.moderate
    var keepAwake = true
    var link = DaemonLink.notRunning
    var energyError: String?
    /// "During calls", kept by the app.
    var calls = CallSetting.ask
    /// The power adapter, then the battery. Empty while fancurve isn't running.
    var energy: [EnergyRow] = []
    /// false with a fancurve from before `energy-mode`.
    var energyAvailable = false
    /// Keep-awake is on, but the battery is at 20 % or less.
    var keepAwakeBatteryLow = false
}

/// Why the fans hold or come down, in a few words, when fancurve names the process behind the heat. Never its pid.
enum DescentLine {
    /// The fans wait for a process that is still at work; nil otherwise.
    static func holding(_ descent: StatusV2.Descent?) -> String? {
        guard let descent, descent.reason == .processBusy, let name = descent.process?.label else { return nil }
        return String(localized: "Holding while \(name) is busy.", comment: "The fans; the argument is a process, like java or Gradle daemon")
    }

    /// While a step down is pending: slowly for a process still at work, sooner for one that is done or once the chip is cool.
    static func pending(_ descent: StatusV2.Descent?) -> String? {
        guard let descent, let name = descent.process?.label else { return nil }
        switch descent.reason {
        case .processBusy: return holding(descent)
        case .processDone:
            return String(localized: "Slowing down: \(name) has finished.", comment: "The fans; the argument is a process, like java or Gradle daemon")
        case .chipCool: return String(localized: "Coming down: the chip has cooled.", comment: "The fans, with the process that made the heat still at work")
        case .noProcess: return nil
        }
    }
}

struct Ladder: Sendable, Equatable {
    enum Style: Sendable { case orange, red, neutral, would }
    var labels: [String]
    var ticks: [String]
    var level: Int?
    var style: Style
    /// Under the pointer, for each level: every fan's speed when the fans run it at different speeds (the labels are fan
    /// 0's), else "".
    var help: [String] = []
    /// Where the marker sits, 0...1 across the ladder.
    var needle: Double?
    /// On the way down: the bar tints the levels of the path and borders where it stops; nil when no step down is pending.
    var path: DescentPath?

    static func position(of temperature: Double, on curve: Curve) -> Double {
        let lower = [40] + curve.thresholds
        let upper = curve.thresholds + [curve.thresholds[curve.thresholds.count - 1] + 12]
        let index = min(curve.level(for: temperature), upper.count - 1)
        let fraction = (temperature - lower[index]) / (upper[index] - lower[index])
        return (Double(index) + min(max(fraction, 0.06), 0.94)) / Double(upper.count)
    }
}

/// Where a pending way down goes from the level in use, at the average of now (PROTOCOL.md, Profiles): one level at a
/// time, each one given up once the average is `hysteresis` under the threshold of the level it leaves. The bands on the
/// bar have no hysteresis, so an average in Aggressive's first band can still stop the fans on its second: this says where.
struct DescentPath: Sendable, Equatable {
    /// The level the fans step to next: `down_to_rpm`'s.
    var next: Int
    /// The lowest level the average of now lets them reach, at most `next`.
    var stop: Int
    /// The average under which they go on below `stop`; nil when `stop` is Apple's.
    var below: Double?

    /// The status writes the average to a tenth of a degree, and fancurve decides on the value it has not rounded: within
    /// half a tenth of a boundary either stop can be the one, and the card names the louder.
    static let rounding = 0.05

    /// On the path: from the next level down to where it stops.
    func contains(_ level: Int) -> Bool { level <= next && level >= stop }

    /// `applied`: the level in use, 1 or more. `land`: the Apple profile is bringing the fans down to macOS, whatever the
    /// average. A fancurve that comes down in one jump (no `step` in its curve) goes straight to `down_to_rpm`.
    static func make(_ status: FancurveStatus, curve: Curve, applied: Int, land: Bool) -> DescentPath? {
        guard applied >= 1, applied <= curve.topLevel else { return nil }
        // The highest level under the one in use with that speed: 0 for Apple. A speed the curve does not have (it
        // cannot be, but the file is read as it is) means the level just below.
        let next = status.downToRpm.flatMap { rpm in (0..<applied).last { curve.rpm[$0] == rpm } } ?? applied - 1
        var stop = next
        if land {
            stop = 0
        } else if curve.step != nil, let average = status.average {
            // fancurve gives up a level while the average plus the hysteresis is under that level's threshold (next_level).
            stop = min(next, curve.level(for: average + curve.hysteresis + rounding))
        }
        return DescentPath(next: next, stop: stop, below: stop > 0 ? curve.thresholds[stop - 1] - curve.hysteresis : nil)
    }

    /// The card's words for the way down, after the countdown to `next` in its title: the pace, where the fans stop at
    /// this average and what takes them lower. nil for a fancurve that comes down in one jump.
    func text(_ curve: Curve, reason: StatusV2.Descent.Reason, land: Bool) -> String? {
        guard let step = curve.step else { return nil }
        // The wait between the levels after the next one (PROTOCOL.md, Profiles, the table of `descent.reason`).
        let pace = Format.duration(land || reason == .processDone ? step : reason == .processBusy ? curve.hold : curve.stepSlow ?? step)
        if land {
            return next == 0 ? String(localized: "This profile leaves them to macOS.")
                : String(localized: "One level every \(pace), then this profile leaves them to macOS.", comment: "The fans on their way down: a wait, then speeds and a temperature")
        }
        if next == 0 {
            let limit = Format.degrees(curve.thresholds[0] - curve.hysteresis)
            return String(localized: "The average has to stay below \(limit) °C until then.", comment: "Until the fans go back to Apple")
        }
        let lowest = PanelModel.speeds(curve.speeds(max(stop, 1)))
        // The lowest speed waits `hold_last` before Apple takes the fans back, whoever made the heat (down_wait).
        let last = Format.duration(curve.holdLast ?? curve.hold)
        guard let below else {
            return String(localized: "One level every \(pace) down to \(lowest), then back to Apple after \(last).", comment: "The fans on their way down: a wait, then speeds and a temperature")
        }
        let limit = Format.degrees(below)
        return stop >= 2
            ? String(localized: "One level every \(pace) down to \(lowest), then \(PanelModel.speeds(curve.speeds(stop - 1))) once the average is below \(limit) °C.", comment: "The fans on their way down: a wait, then speeds and a temperature")
            : String(localized: "One level every \(pace) down to \(lowest), then back to Apple once the average has been below \(limit) °C for \(last).", comment: "The fans on their way down: a wait, a speed, a temperature and the wait at the lowest speed")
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
    /// fancurve drives the fan, and it has stood still for 10 s or more: the detail says so, in amber.
    var notTurning = false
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
    /// A Mac without fans (MacBook Air): Overview leaves out the curve, the fan table and By hand.
    var fanless = false
    /// Each fan's range, from the SMC: History labels its curve levels on these, as fancurve runs them.
    var limits: [FanLimits] = []
    var sensors: [SensorReading]
    var sensorsCaption: String
    var curve: Curve
    /// The band highlighted in History, nil while fancurve isn't running or leaves the fans to Apple.
    var level: Int?
    var profile = ProfileRow(selected: .moderate)
    var hand = HandControl(percent: 0)
    var quiet = QuietControl()
    var settings = SettingsModel()
    var link = DaemonLink.notRunning
    /// fancurve holds the "chip is hot" sleep assertion.
    var keepingAwake = false
    /// The chip is hot enough to keep the Mac awake, but the battery is at 20 % or less.
    var awakeBlocked = false
    /// Under the card, in keep-awake's place, when a fan fancurve drives isn't turning: which one and what it is asked for.
    var notTurning: String?
    var source: StatusV2.PowerSource?
    /// A call waits for an answer: the question over the top of the panel.
    var call: CallCard?

    static let empty = make(status: nil, smc: SMCSample(), fallbackCurve: .standard, now: .now)

    /// `manualEnded`: when max cooling last turned manual mode off, as the app saw it in the events.
    static func make(
        status: FancurveStatus?, smc: SMCSample, fallbackCurve: Curve, now: Date, manualEnded: Date? = nil,
        lastDuration: ManualDuration = .untilSwitchBack, calendar: Calendar = .current, call: CallCard? = nil,
        calls: CallSetting = .ask, quiet phase: CallQuiet.Phase = .idle, app: AppVersion? = .bundle
    ) -> PanelModel {
        let v2 = status?.v2
        let active = v2?.profile ?? .moderate
        let runsFans = status?.profileRunsFans ?? true
        /// The Apple profile chosen with the fans up: they come down a level at a time whatever the average, then macOS has them.
        let toApple = active.curve == nil && v2?.isDark != true ? String(localized: "This profile leaves them to macOS.") : nil
        // Without a curve in the status (the Apple profile, fancurve not running) the app's own, on this Mac's fans as
        // fancurve would run it, on the limits the SMC gives (the status has fancurve's own only with a curve); a curve
        // from fancurve is as it says, each fan's levels on its last good limits or (an older fancurve) the same rpm on all.
        let limits = smc.fans.map(\.limits)
        let curve = status?.curve ?? (v2 == nil ? fallbackCurve : Profile.moderate.curve ?? fallbackCurve).scaled(to: limits)
        // Older than this app: no `quiet`, no `service`, or a service of a lower version or build.
        let older = v2?.service.map { service in app.map(service.isOlder) ?? false } ?? true
        let link: DaemonLink = status == nil ? .notRunning : v2 == nil ? .outdated
            : v2?.quiet == nil || older ? .needsUpdate : .ready
        let manual = status?.isSafetyMaximum == true ? nil : status?.manual
        var profile = ProfileRow(selected: active, disabled: !link.takesCommands)
        var hand = HandControl(percent: ManualSpeed.percent(of: smc.fans), enabled: link.takesCommands, caption: link.reason ?? "")
        // Held: Stay Quiet, or Quiet Fans turned on without a call. It lasts until it is turned off, not until a call ends.
        let held = phase == .held
        let quiet = QuietControl(
            on: phase == .quiet || phase == .confirming || held || v2?.isQuiet == true, enabled: v2?.quiet != nil && link.takesCommands)
        if let v2 {
            profile.source = v2.powerSource == .battery ? String(localized: "Battery") : String(localized: "Power adapter")
            profile.onBattery = v2.powerSource == .battery
            profile.other = v2.powerSource == .battery
                ? String(localized: "On power adapter: \(v2.profileAc.name)") : String(localized: "On battery: \(v2.profileBattery.name)")
            // In manual mode only who drives the fans changes: the energy mode stays.
            let paused = runsFans
                ? String(localized: "Drag to set both fans yourself. \(active.name) pauses until you switch back.")
                : String(localized: "Drag to set both fans yourself. Apple's fan control pauses until you switch back.")
            hand.caption = paused
            if !runsFans { profile.text = active.body }
        }
        let hottest = smc.hottest
        var menu = MenuBarState.make(status: status, hottest: hottest?.value)
        let hottestNow = ReadingLabel(
            value: (hottest?.value ?? status?.reading).map { Format.temperature($0) } ?? "—",
            label: String(localized: "Hottest now on", comment: "Followed by the sensor's key"), key: hottest?.key ?? status?.sensor)
        var hero = hottestNow
        var side: ReadingLabel?
        var ladder = Ladder(
            labels: curve.rpm.indices.map(curve.label), ticks: curve.thresholds.map { Format.degrees($0) + "°" },
            level: nil, style: .neutral, help: curve.rpm.indices.map { fanSpeeds(curve, $0) }, needle: nil)
        var card: StatusCard
        var footer = String(localized: "fancurve isn’t running")
        var caption = String(localized: "Hottest first; the top one is fancurve’s reading")
        var level: Int?

        if let status {
            let applied = curve.clamped(status.level)
            let age = max(0, Int((now.timeIntervalSince1970 - status.updated).rounded()))
            level = applied
            ladder.level = applied
            footer = String(localized: "fancurve running, last reading \(Format.seconds(age)) ago")
            if let average = status.average, !status.warming {
                hero = ReadingLabel(
                    value: Format.temperature(average), label: String(localized: "Average, last \(Format.seconds(active.averageSeconds))"), key: nil)
                ladder.needle = Ladder.position(of: average, on: curve)
                if let reading = status.reading ?? hottest?.value, let key = status.reading == nil ? hottest?.key : status.sensor {
                    side = ReadingLabel(value: Format.temperature(reading), label: String(localized: "Now on", comment: "Followed by the sensor's key"), key: key)
                }
            }

            // The safety cards say the fans are at maximum only if fancurve could set them.
            let failed = status.fans.contains(where: \.error)
            if status.reason == .sensors {
                let silent = Format.seconds(status.failedReadings * 5)
                hero = ReadingLabel(value: "—", label: String(localized: "No reading for \(silent)"), key: nil)
                side = nil
                ladder.needle = nil
                ladder.level = curve.topLevel
                ladder.style = .red
                level = curve.topLevel
                footer = String(localized: "fancurve running, last good reading \(silent) ago")
                caption = String(localized: "Not answering for \(silent)")
                hand.enabled = false
                hand.tone = .red
                if link.takesCommands { hand.caption = String(localized: "Not available while the sensors don’t answer.") }
                card = StatusCard(
                    tone: .red, icon: .alert,
                    title: failed ? String(localized: "Sensors not answering: fan write failed")
                        : String(localized: "Sensors not answering: fans at maximum"),
                    detail: String(localized: "\(status.failedReadings) readings in a row failed. Maximum until the sensors answer again."))
            } else if status.isSafetyMaximum {
                let on = Format.degrees(curve.emergencyOn), off = Format.degrees(curve.emergencyOff)
                let ended = v2?.event.flatMap { $0.type == StatusV2.Event.manualOffMaxCooling ? Date(timeIntervalSince1970: $0.time) : nil }
                    ?? manualEnded
                ladder.style = .red
                ladder.level = curve.topLevel
                level = curve.topLevel
                hand.enabled = false
                hand.tone = .red
                if link.takesCommands {
                    hand.caption = ended.map {
                        String(localized: "Turned off at \(Format.time($0, calendar)) by max cooling. You can take over again once the chip reads below \(off) °C.")
                    } ?? String(localized: "Not available while the chip is at \(on) °C or more. Back once it reads below \(off) °C.")
                }
                card = StatusCard(
                    tone: .red, icon: .alert,
                    title: failed ? String(localized: "Max cooling: fan write failed") : String(localized: "Max cooling: fans at full speed"),
                    detail: ended == nil
                        ? String(localized: "The chip read \(on) °C or more twice in a row. Full speed until it reads below \(off) °C.")
                        : String(localized: "The chip read \(on) °C or more twice in a row, so manual mode is off. Full speed until it reads below \(off) °C, then \(active.name)."))
            } else if status.warming {
                hero = hottestNow
                side = nil
                ladder.needle = nil
                footer = String(localized: "fancurve running, reading every second")
                card = StatusCard(
                    tone: .neutral, icon: .wake, title: String(localized: "Measuring after wake"),
                    detail: String(localized: "\(FancurveStatus.warmTarget) readings, 1 s apart. Then fancurve sets the fans from their average."),
                    dots: min(max(status.warmReadings, 0), FancurveStatus.warmTarget))
            } else if let v2, v2.isQuiet, !v2.isDark {
                // A call is on: the fans are with Apple until the app lets go. fancurve lowers the energy mode to Automatic
                // and to Low Power when the chip is hot; the card says what macOS reports for this power source.
                ladder.style = .would
                ladder.level = curve.clamped(status.curveLevel)
                level = nil
                profile.paused = true
                let mode = v2.energyMode?.mode(on: v2.powerSource)
                let target = v2.energyModePending?.mode(on: v2.powerSource)
                let energy: String?
                let lowSince = v2.quiet?.lowPowerSince
                if let since = lowSince, mode == 1 {
                    energy = String(localized: "Low Power since \(Format.time(Date(timeIntervalSince1970: since), calendar)): the chip got hot.")
                } else if lowSince != nil, target == nil, let error = v2.energyMode?.error {
                    energy = EnergyModeError.message(error)
                } else if mode == 0 && target == nil {
                    energy = String(localized: "Energy mode Automatic, or Low Power if the chip gets hot.")
                } else if let target {
                    energy = String(localized: "Applying \(EnergyRow.name(target))…")
                } else {
                    energy = mode == 1 ? String(localized: "Low Power Mode stays on.")
                        : mode == 2 ? String(localized: "High Power Mode stays on.") : nil
                }
                let detail = [
                    held ? String(localized: "Fans with Apple until you turn Quiet Fans off.") : String(localized: "Fans with Apple until the call ends."),
                    energy,
                    runsFans ? String(localized: "Max cooling still applies.") : nil,
                ].compactMap(\.self).joined(separator: " ")
                card = StatusCard(
                    tone: .neutral, icon: .call,
                    title: held ? String(localized: "Fans kept quiet", comment: "Quiet Fans is on, with no call") : String(localized: "Quiet for your call"),
                    detail: detail,
                    button: String(localized: "End Now"), action: .endQuiet)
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
                hand.until = manual.until.map { String(localized: "Back at \(Format.time(Date(timeIntervalSince1970: $0), calendar))") } ?? ""
                hand.ends = manual.until.map { Date(timeIntervalSince1970: $0) }
                let maximum = Format.degrees(curve.emergencyOn)
                card = StatusCard(
                    tone: .blue, icon: .hand, title: String(localized: "Manual: both fans at \(manual.percent)%"),
                    detail: left.map {
                        String(localized: "\(active.name) comes back in \(Format.countdown($0)). Max cooling at \(maximum) °C turns manual mode off.")
                    } ?? String(localized: "\(active.name) is paused until you switch back. Max cooling at \(maximum) °C turns manual mode off."),
                    button: String(localized: "Back to \(active.name)"))
            } else if status.fans.isEmpty, smc.fans.isEmpty {
                // A Mac without fans (MacBook Air): fancurve stays up for the sensors, the history and the processes.
                level = nil
                card = StatusCard(
                    tone: .neutral, icon: .fan, title: String(localized: "This Mac has no fans"),
                    detail: String(localized: "fancurve records temperatures and processes."))
            } else if !runsFans, let v2 {
                let stopped = !smc.fans.isEmpty && smc.fans.allSatisfy { $0.current < 1 }
                let nearMaximum = !smc.fans.isEmpty && smc.fans.allSatisfy { $0.current >= $0.maximum * 0.9 }
                let would = status.average.map { curve.level(for: $0) } ?? 0
                // Describe the mode that macOS has confirmed for this power source.
                var detail: String
                switch v2.energyMode?.mode(on: v2.powerSource) {
                case 1:
                    detail = stopped ? String(localized: "Low Power Mode is on. The Mac runs slower and stays cool with the fans off.")
                        : String(localized: "Low Power Mode is on. The Mac runs slower and cooler.")
                case 2:
                    detail = nearMaximum
                        ? String(localized: "High Power Mode is on. The Mac runs faster and hotter, so Apple has the fans near maximum.")
                        : String(localized: "High Power Mode is on. The Mac runs faster and hotter.")
                default:
                    detail = would > 0
                        ? String(localized: "This profile leaves them to macOS. \(Profile.moderate.name) would run them at \(speeds(curve.speeds(would))).")
                        : String(localized: "This profile leaves them to macOS.")
                }
                if v2.powerSource == .battery, v2.profileAc != active {
                    detail = String(localized: "On battery the profile is \(active.name). \(v2.profileAc.name) comes back when you plug in.")
                    profile.text = active.summary + " " + String(localized: "On power adapter the profile is \(v2.profileAc.name).")
                }
                if let error = v2.energyMode?.error { profile.text = EnergyModeError.message(error) }
                level = nil
                card = StatusCard(
                    tone: .neutral, icon: .fan,
                    title: stopped ? String(localized: "Apple controls the fans. They are stopped.") : String(localized: "Apple controls the fans."),
                    detail: detail)
            } else if applied == 0 || status.state == .asleep {
                ladder.level = 0
                level = 0
                let stopped = !smc.fans.isEmpty && smc.fans.allSatisfy { $0.current < 1 }
                card = StatusCard(
                    tone: .neutral, icon: .fan,
                    title: stopped ? String(localized: "Apple controls the fans. They are stopped.") : String(localized: "Apple controls the fans."),
                    detail: String(localized: "The curve takes over once the average stays at \(Format.degrees(curve.thresholds[0])) °C or more for two readings in a row."))
            } else if status.appleIsHigher {
                card = StatusCard(
                    tone: .neutral, icon: .fan, title: String(localized: "Apple is spinning the fans faster"),
                    detail: String(localized: "The curve asks for \(speeds(curve.speeds(applied))). fancurve never goes below Apple, so Apple keeps them."))
            } else if let downIn = status.downIn {
                let left = max(0, downIn - (now.timeIntervalSince1970 - status.updated))
                // A cool chip lets go of the hold only while the average is under the first step.
                let below = Format.degrees(curve.thresholds[v2?.descent?.reason == .chipCool ? 0 : applied - 1] - curve.hysteresis)
                let clock = Format.clock(left)
                let path = DescentPath.make(status, curve: curve, applied: applied, land: toApple != nil)
                // `down_to_rpm` is fan 0's: the level it names, on every fan
                let target = (status.downToRpm ?? 0) > 0 ? path.map { speeds(curve.speeds($0.next)) } ?? speed(status.downToRpm ?? 0) : nil
                ladder.style = .orange
                ladder.path = path
                if curve.step == nil {
                    // A fancurve that still comes down in one jump.
                    card = StatusCard(
                        tone: .orange, icon: .timer,
                        title: target.map { String(localized: "Down to \($0) in \(clock)") } ?? String(localized: "Back to Apple in \(clock)"),
                        detail: String(localized: "The average has been below \(below) °C for \(Format.clock((status.downHold ?? curve.hold) - left)). If it stays there, the fans slow down."))
                } else if downIn <= 0 {
                    // The wait is over: only the reading of this moment still asks for this level.
                    let reads = Format.degrees(curve.thresholds[applied - 1])
                    card = StatusCard(
                        tone: .orange, icon: .timer,
                        title: target.map { String(localized: "Down to \($0) when the reading drops") } ?? String(localized: "Back to Apple when the reading drops"),
                        detail: String(localized: "The average is low enough, but the hottest sensor still reads \(reads) °C or more."))
                } else {
                    // The path, not only this step's limit: at 64.3 °C with Aggressive the fans step from its level 3 to 2 and
                    // stay there, though the average sits in level 1's band (level 1 needs it under 68 − 4 °C).
                    let way = path?.text(curve, reason: v2?.descent?.reason ?? .noProcess, land: toApple != nil)
                    card = StatusCard(
                        tone: .orange, icon: .timer,
                        title: target.map { String(localized: "Down to \($0) in \(clock)") } ?? String(localized: "Back to Apple in \(clock)"),
                        detail: [DescentLine.pending(v2?.descent), way].compactMap(\.self).joined(separator: " "))
                }
            } else {
                let below = Format.degrees(curve.thresholds[applied - 1] - curve.hysteresis)
                let band = applied == curve.topLevel
                    ? String(localized: "Above \(Format.degrees(curve.thresholds[applied - 1])) °C.")
                    : String(localized: "Band \(Format.degrees(curve.thresholds[applied - 1]))–\(Format.degrees(curve.thresholds[applied])) °C.")
                let hold = Format.duration(curve.hold)
                let detail: String
                if let step = curve.step {
                    // The waits of PROTOCOL.md, Profiles: the pace depends on who made the heat.
                    let holding = DescentLine.holding(v2?.descent)
                    let reason = v2?.descent?.reason ?? .noProcess
                    let rule: String
                    if applied == 1 {
                        // The lowest speed waits `hold_last` whoever made the heat, a process at work too (down_wait).
                        let wait = Format.duration(curve.holdLast ?? curve.hold)
                        rule = String(localized: "Below \(below) °C for \(wait) the fans go back to Apple.")
                    } else if reason == .noProcess || reason == .chipCool {
                        rule = String(localized: "Below \(below) °C the fans come down a level at a time: after \(hold), then every \(Format.duration(curve.stepSlow ?? step)).")
                    } else {
                        rule = String(localized: "Below \(below) °C the fans come down a level every \(reason == .processBusy ? hold : Format.duration(step)).")
                    }
                    detail = (holding ?? band) + " " + (toApple ?? rule)
                } else {
                    // A fancurve that still comes down in one jump.
                    let slow = curve.holdFar.map {
                        String(localized: "The fans slow down after \(hold) below \(below) °C, or \(Format.duration($0)) after a big drop.")
                    } ?? String(localized: "The fans slow down after \(hold) below \(below) °C.")
                    detail = band + " " + slow
                }
                ladder.style = .orange
                card = StatusCard(
                    tone: .orange, icon: .fan, title: String(localized: "fancurve holds the fans at \(speeds(curve.speeds(applied)))"),
                    detail: detail)
            }
        } else {
            let would = hottest.map { curve.level(for: $0.value) }
            let owner = smc.fans.contains(where: \.isManual) ? String(localized: "The fans are set manually.") : String(localized: "Apple controls the fans.")
            ladder.level = would
            ladder.style = .would
            ladder.needle = hottest.map { Ladder.position(of: $0.value, on: curve) }
            card = StatusCard(
                tone: .amber, icon: .alert, title: String(localized: "fancurve isn’t running"),
                detail: would.map { $0 > 0 ? owner + " " + String(localized: "fancurve would run them at \(speeds(curve.speeds($0))).") : owner } ?? owner)
        }

        // The fans are quiet whatever the card says: a manual set now would start when the quiet ends. Quiet Fans, on
        // right under the slider, says why; the caption's line goes to it, at the panel's fixed height.
        if v2?.isQuiet == true, hand.enabled {
            hand.enabled = false
            hand.caption = ""
        }
        // An older fancurve runs the fans as before; what it lacks (quiet during calls) waits for the update.
        if link == .needsUpdate { footer = String(localized: "fancurve update pending") }
        if status?.manualSuspended == true {
            card.detail += " " + (v2?.isDark == true ? String(localized: "Manual resumes when the Mac wakes up fully.")
                : held ? String(localized: "Manual resumes afterwards.", comment: "After Quiet Fans is turned off") : String(localized: "Manual resumes after the call."))
        }
        card.report = status.map { $0.fans.contains(where: \.error) } ?? true
        if hand.tone == .gray, card.tone == .orange { hand.tone = .orange }
        menu.badge = call != nil
        // Manual mode is suspended during quiet: the tortoise takes the hand's place, never both.
        menu.quiet = quiet.on
        if menu.quiet { menu.hand = false }
        menu.accessibilityLabel = String(localized: "Chip \(menu.text). \(card.title)") + (call.map { ". " + $0.title } ?? "")
            + (menu.quiet ? ". " + String(localized: "Quiet Fans on", comment: "Menu bar: spoken when quiet is on") : "")
        let fans = smc.fans.enumerated().map { fanRow($0.offset, $0.element, status: status, manual: manual != nil) }
        return PanelModel(
            now: now, menu: menu, hero: hero, side: side, card: card, ladder: ladder,
            fans: fans,
            footer: footer, footerIsWarning: status == nil, fanless: smc.fans.isEmpty && (status?.fans.isEmpty ?? true), limits: limits,
            sensors: smc.sensors, sensorsCaption: caption, curve: curve, level: level, profile: profile, hand: hand, quiet: quiet,
            settings: SettingsModel(
                ac: v2?.profileAc ?? .moderate, battery: v2?.profileBattery ?? .moderate, keepAwake: v2?.keepAwake.enabled ?? true,
                link: link, energyError: v2?.energyMode?.error.map(EnergyModeError.message), calls: calls,
                energy: v2.map { v2 in [.ac, .battery].map { EnergyRow.make($0, v2) } } ?? [],
                energyAvailable: v2?.energyOverride != nil, keepAwakeBatteryLow: v2?.keepAwakeBatteryLow == true),
            link: link, keepingAwake: v2?.keepAwake.active == true,
            awakeBlocked: v2?.keepAwakeBatteryLow == true && (status?.average ?? 0) >= StatusV2.KeepAwake.hotAt,
            notTurning: status == nil ? nil : notTurning(fans, smc.fans), source: v2?.powerSource, call: call)
    }

    /// "4,000 rpm", or "maximum" for the top of the curve.
    private static func speed(_ rpm: Double) -> String { rpm < 0 ? String(localized: "maximum", comment: "Fan speed: each fan's maximum") : Format.speed(rpm) }

    /// A level's speeds on every fan (`Curve.speeds`): "4,000 rpm" when they are the same, "3,765–4,300 rpm" from the
    /// slowest to the fastest when they are not, "maximum" at the top.
    static func speeds(_ values: [Double]) -> String {
        guard let low = values.min(), let high = values.max(), low > 0 else { return speed(values.min() ?? 0) }
        return Format.rpm(low) == Format.rpm(high) ? Format.speed(low) : Format.speedRange(low, high)
    }

    /// The bar's help for `level`: the speed of each fan fancurve drives, one per line with its number, when they are
    /// not all the same; else "".
    static func fanSpeeds(_ curve: Curve, _ level: Int) -> String {
        let speeds = (curve.rpmFans ?? []).indices.compactMap { fan in curve.speed(fan: fan, level: level).map { (fan, $0) } }
        guard speeds.count > 1, speeds.allSatisfy({ $0.1 > 0 }), Set(speeds.map { Format.rpm($0.1) }).count > 1 else { return "" }
        return speeds.map { String(localized: "Fan \($0.0 + 1): \(Format.speed($0.1))", comment: "Under the pointer on a level of the curve") }
            .joined(separator: "\n")
    }

    /// The line under the card for the fans that stand still while fancurve drives them: the speed asked of one, the
    /// count of several. One line, in the place of keep-awake's, so the panel keeps its height and the fan rows stay in
    /// view; what to do is in the FAQ.
    static func notTurning(_ rows: [FanRow], _ readings: [FanReading]) -> String? {
        let still = rows.indices.filter { rows[$0].notTurning && readings.indices.contains($0) }
        guard let first = still.first else { return nil }
        guard still.count == 1 else {
            return String(localized: "\(still.count) fans aren’t turning: fancurve is driving them", comment: "Two fans or more. One line under the card: keep it short")
        }
        // fancurve asks a fan that does not turn for its maximum (PROTOCOL.md, A fan that does not turn): the SMC's target
        // for it, else the fan's maximum. Never the status's `target_rpm`, which stays the curve's or fan 0's manual rpm.
        let fan = readings[first]
        guard let asked = [fan.target, fan.maximum].first(where: { $0 >= 1 }) else {
            return String(localized: "Fan \(first + 1) isn’t turning: fancurve is driving it at its maximum", comment: "One line under the card: keep it short")
        }
        return String(localized: "Fan \(first + 1) isn’t turning: fancurve asks for \(Format.speed(asked))", comment: "One line under the card: keep it short")
    }

    /// The SMC accelerates a fan gradually (from standstill to full speed takes about 8 s), so right after a new
    /// target the fan is still far below it: say so instead of looking as if nothing happened.
    static func spinningUp(_ fan: FanReading) -> Bool {
        fan.isManual && fan.target - fan.current > max(300, fan.target * 0.1)
    }

    private static func fanRow(_ index: Int, _ fan: FanReading, status: FancurveStatus?, manual: Bool) -> FanRow {
        var row = FanRow(
            name: String(localized: "Fan \(index + 1)"), minimum: Format.rpm(fan.minimum), current: Format.rpm(fan.current),
            maximum: Format.rpm(fan.maximum), control: "Apple", detail: String(localized: "automatic", comment: "A fan Apple controls"), dot: .gray)
        let file = status.flatMap { $0.fans.indices.contains(index) ? $0.fans[index] : nil }
        // A fan whose limits never read right is not driven (PROTOCOL.md, Each fan's levels): that, not the write, is why.
        let failed = file?.noLimits == true
            ? String(localized: "limits look wrong", comment: "A fan whose minimum or maximum speed reads wrong, so fancurve does not drive it")
            : String(localized: "write failed", comment: "A fan the daemon could not set")
        let spinning = String(localized: "spinning up…")
        // fancurve's own word, after 10 s under about 100 rpm: "spinning up…" would otherwise last for as long as the fan stands still.
        let still = String(localized: "not turning", comment: "A fan fancurve drives that stands still")
        row.notTurning = fan.isManual && file?.error != true && file?.notTurning == true
        if manual, fan.isManual {
            row.control = String(localized: "Manual", comment: "Who controls a fan")
            row.detail = file?.error == true ? failed : row.notTurning ? still
                : spinningUp(fan) ? spinning : String(localized: "target \(Format.rpm(fan.target))")
            row.dot = .blue
        } else if let status, fan.isManual {
            // `target_rpm` is fan 0's: on the curve each fan has its own level speed (`rpm_fans`)
            let asked = status.reason == .curve ? status.curve?.speed(fan: index, level: status.level) ?? status.targetRpm : status.targetRpm
            let maximum = status.isSafetyMaximum || asked < 0
            row.control = "fancurve"
            row.detail = file?.error == true ? failed : row.notTurning ? still
                : spinningUp(fan) ? spinning : maximum ? String(localized: "maximum", comment: "Fan speed: each fan's maximum")
                : String(localized: "curve \(Format.rpm(asked))")
            row.dot = status.isSafetyMaximum ? .red : .orange
        } else if fan.isManual {
            row.control = String(localized: "Manual", comment: "Who controls a fan")
            row.detail = String(localized: "target \(Format.rpm(fan.target))")
        } else if file?.error == true {
            // After a write that failed fancurve gives the fan back to Apple: the failure must still show.
            row.detail = failed
        } else if file?.byApple == true, status?.profileRunsFans == true {
            row.detail = String(localized: "higher than curve")
        }
        return row
    }
}
