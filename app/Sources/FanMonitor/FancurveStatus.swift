import Foundation

/// The curve fancurve follows: `rpm[level]` applies while the average is below `thresholds[level]`.
struct Curve: Decodable, Sendable, Equatable {
    var thresholds: [Double]
    /// 0 = Apple's automatic, -1 = each fan's maximum. From fancurve: fan 0's levels (PROTOCOL.md, Status). In the app's
    /// own curves (`Profile.curve`): the reference fan's, a maximum of `referenceMaximum`.
    var rpm: [Double]
    /// Every fan's levels, as fancurve runs them on each fan's limits (since 9 Dec 2026), in the order of `fans`: nil
    /// for a fan fancurve does not drive (no plausible limits). nil as a whole from an older fancurve, which ran `rpm` on
    /// every fan, and in the app's own reference curves until `scaled(to:)`.
    var rpmFans: [[Double]?]? = nil
    var hysteresis: Double
    var hold: Double
    var emergencyOn: Double
    var emergencyOff: Double
    /// The shorter wait when the temperature has dropped by two levels or more; nil with older daemons.
    var holdFar: Double?
    /// The way down one level at a time (PROTOCOL.md, Profiles): seconds between levels once the responsible process is
    /// done, with nobody to name, and before the lowest speed goes back to Apple. nil with the daemons that came down
    /// in one jump.
    var step: Double?
    var stepSlow: Double?
    var holdLast: Double?

    static let standard = Curve(
        thresholds: [68, 75, 82, 88, 94], rpm: [0, 2500, 3200, 4000, 4800, -1],
        hysteresis: 4, hold: 180, emergencyOn: 105, emergencyOff: 100)

    var isValid: Bool { !thresholds.isEmpty && rpm.count == thresholds.count + 1 }
    var topLevel: Int { rpm.count - 1 }

    func level(for temperature: Double) -> Int {
        thresholds.count { temperature >= $0 }
    }

    func clamped(_ level: Int) -> Int { min(max(level, 0), topLevel) }

    /// "Apple", "2,500", "Max": fan 0's, or the first fan's that fancurve drives.
    func label(_ level: Int) -> String {
        let value = speeds(level)[0]
        return value == 0 ? "Apple" : value < 0 ? String(localized: "Max", comment: "The top of the curve: each fan's maximum") : Format.rpm(value)
    }

    /// The rpm at `level` of each fan fancurve drives, fan 0 first: one value when the curve does not say each fan's.
    func speeds(_ level: Int) -> [Double] {
        let level = clamped(level)
        let driven = rpmFans?.compactMap { $0?[level] } ?? []
        return driven.isEmpty ? [rpm[level]] : driven
    }

    /// Fan `fan`'s rpm at `level`: nil for a fan fancurve does not drive; fan 0's when the curve does not say each fan's.
    func speed(fan: Int, level: Int) -> Double? {
        let level = clamped(level)
        guard let fans = rpmFans, fans.indices.contains(fan) else { return rpm[level] }
        return fans[fan]?[level]
    }

    // MARK: The levels on each fan's limits (fancurve.c, level_rpm)

    /// The maximum of the fan the curves' rpm are written for: the 16" MacBook Pro M2 to M5 Pro/Max.
    static let referenceMaximum = 5777.0
    /// The maximums a fan can have (smc.h, FAN_MAX_LOW and FAN_MAX_HIGH); others are a broken reading.
    static let plausibleMaximum = 1000.0...20_000.0

    /// smc.h's fan_limits_plausible: fancurve keeps no other limits, and does not drive a fan that never had any.
    static func limitsPlausible(minimum: Double, maximum: Double) -> Bool {
        minimum > 0 && maximum > minimum && plausibleMaximum.contains(maximum)
    }

    /// fancurve.c's level_rpm, its twin: the one place the rule lives in the app. `level` of this curve, written for the
    /// reference fan, on a fan with these limits (chosen on 9 Dec 2026, "never slower than before"):
    /// - with the reference maximum or a higher one, the same share of its own maximum: louder on a faster fan;
    /// - on a slower fan the curve's rpm for every level under its maximum; the levels at or above it and the maximum
    ///   share what is left up to the maximum in equal steps, from the last level kept, or its minimum;
    /// - to the nearest rpm, never below the minimum or above the maximum.
    /// 0 (Apple) and -1 (the maximum) stay, and so does the curve's rpm on limits that are not plausible.
    func levelRpm(_ level: Int, minimum: Double, maximum: Double) -> Double {
        let level = clamped(level), reference = rpm[level]
        guard reference > 0, Curve.limitsPlausible(minimum: minimum, maximum: maximum) else { return reference }
        var value = reference
        if maximum >= Curve.referenceMaximum {
            value = (reference * maximum / Curve.referenceMaximum).rounded(.toNearestOrAwayFromZero)
        } else {
            // fit: the first level not under the maximum; it, those above and the maximum (top) share the rest
            let top = topLevel
            var fit = 1
            while fit < top, rpm[fit] > 0, rpm[fit] < maximum { fit += 1 }
            if level >= fit {
                let base = fit > 1 && rpm[fit - 1] > minimum ? rpm[fit - 1] : minimum
                value = (base + (maximum - base) * Double(level - fit + 1) / Double(top - fit + 1)).rounded(.toNearestOrAwayFromZero)
            }
        }
        return min(max(value, minimum), maximum)
    }

    /// The app's own reference curve as fancurve runs it on these fans, for where the status has no curve (the Apple
    /// profile, fancurve not running): each fan's levels, `rpm` fan 0's; nil for a fan without plausible limits, which
    /// fancurve would not drive. A curve that already says each fan's, or no fans, stays as it is.
    func scaled(to fans: [FanLimits]) -> Curve {
        guard rpmFans == nil, !fans.isEmpty else { return self }
        var curve = self
        curve.rpmFans = fans.map { fan in
            Curve.limitsPlausible(minimum: fan.minimum, maximum: fan.maximum)
                ? rpm.indices.map { levelRpm($0, minimum: fan.minimum, maximum: fan.maximum) } : nil
        }
        curve.rpm = curve.rpmFans?.first.flatMap { $0 } ?? rpm
        return curve
    }
}

extension Curve {
    private enum CodingKeys: String, CodingKey {
        case thresholds, rpm, rpmFans, hysteresis, hold, emergencyOn, emergencyOff, holdFar, step, stepSlow, holdLast
    }

    /// In an extension, so the memberwise initializer stays. `rpm_fans` that is not a list of lists of numbers or nulls
    /// (a fan fancurve does not drive), or whose lists do not have a value for every level, reads as absent: a bad value
    /// never costs the whole status.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        thresholds = try container.decode([Double].self, forKey: .thresholds)
        rpm = try container.decode([Double].self, forKey: .rpm)
        hysteresis = try container.decode(Double.self, forKey: .hysteresis)
        hold = try container.decode(Double.self, forKey: .hold)
        emergencyOn = try container.decode(Double.self, forKey: .emergencyOn)
        emergencyOff = try container.decode(Double.self, forKey: .emergencyOff)
        holdFar = try container.decodeIfPresent(Double.self, forKey: .holdFar)
        step = try container.decodeIfPresent(Double.self, forKey: .step)
        stepSlow = try container.decodeIfPresent(Double.self, forKey: .stepSlow)
        holdLast = try container.decodeIfPresent(Double.self, forKey: .holdLast)
        let fans = (try? container.decodeIfPresent([[Double]?].self, forKey: .rpmFans)) ?? nil
        rpmFans = fans.flatMap { [count = rpm.count] in !$0.isEmpty && $0.allSatisfy { $0 == nil || $0?.count == count } ? $0 : nil }
    }
}

/// What the fancurve daemon writes to /var/run/fancurve.json after every control cycle.
struct FancurveStatus: Decodable, Sendable, Equatable {
    enum State: String, Decodable, Sendable { case running, asleep, stopped }
    enum Reason: String, Decodable, Sendable {
        /// `quiet`: a call is on, and the fans are with Apple in place of the curve or of manual mode.
        case curve, manual, apple, emergency, sensors, quiet, lid, other
        init(from decoder: Decoder) throws {
            self = Reason(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }
    struct Fan: Decodable, Sendable, Equatable {
        var byApple: Bool
        var error: Bool
        /// fancurve holds the fan in manual at a target at or above its minimum, and it has read under about 100 rpm for
        /// 10 s or more. false when absent (older daemons) or not a boolean: a bad value never costs the whole status.
        var notTurning = false
        /// (10 Dec 2026) The fan never had plausible limits (smc.h), so fancurve does not drive it; with `Ftst` it drives
        /// none of the fans. false when absent (older daemons) or not a boolean.
        var noLimits = false
        /// (10 Dec 2026) With `fans_by` `nobody`: this fan is not held at its maximum, and nobody drives it. false when
        /// absent or not a boolean.
        var byNobody = false
    }

    var updated: Double
    var state: State
    var warming: Bool
    var warmReadings: Int
    var average: Double?
    var reading: Double?
    var sensor: String?
    var failedReadings: Int
    /// What is applied: a curve level, or one past the top for the safety maximum.
    var level: Int
    var curveLevel: Int
    var targetRpm: Double
    var reason: Reason
    var downIn: Double?
    var downToRpm: Double?
    /// The wait that applies now to the pending step down (180, 90, 60, 30, 20 or 0). Absent in version 1.
    var downHold: Double?
    /// nil when Apple controls the fans (version 2).
    var curve: Curve?
    var fans: [Fan]
    /// What version 2 adds; nil with the daemon installed before profiles existed.
    var v2: StatusV2?
    /// `fans_by` and `fans_by_until` (10 Dec 2026), read apart from the rest, as `v2` is.
    private var who: Who?

    /// Who has the fans while fancurve does not drive the ones its profile, manual mode or max cooling hand it.
    enum FansBy: String, Sendable {
        /// With `Ftst` a fan never had plausible limits, so every fan stays with Apple.
        case limits
        /// macOS does not give the fans up: they stay with it for 10 minutes, or until a command.
        case macos
        /// `Ftst` cannot be cleared: fancurve holds every fan in manual at its maximum.
        case maxHeld = "max_held"
        /// The same, and a fan cannot be held there (`Fan.byNobody`): nobody drives it. A cooling failure.
        case nobody
    }

    /// A word this app does not know, or a value of another kind, reads as absent: never the whole status.
    private struct Who: Decodable, Sendable, Equatable {
        var fansBy: FansBy?
        var until: Double?
        private enum CodingKeys: String, CodingKey { case fansBy, fansByUntil }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            fansBy = ((try? container.decodeIfPresent(String.self, forKey: .fansBy)) ?? nil).flatMap(FansBy.init(rawValue:))
            until = fansBy == .macos ? (try? container.decodeIfPresent(Double.self, forKey: .fansByUntil)) ?? nil : nil
        }
    }

    static let staleAfter: TimeInterval = 15
    static let warmTarget = 5
    /// After a wake the file is the one fancurve wrote before the sleep until its first cycle, a few seconds later:
    /// for this long such a file means fancurve is waking, not stopped.
    static let wakeGrace: TimeInterval = 10

    static var path: String {
        ProcessInfo.processInfo.environment["FANCURVE_STATUS"] ?? "/var/run/fancurve.json"
    }

    /// The status when fancurve is running; nil when the file is unreadable, says "stopped" or is stale, also when it
    /// is dated ahead of `now` (a clock set back would otherwise keep an old file fresh). `wokeAt`: the Mac woke then,
    /// with fancurve running before the sleep; a file written before it still counts for `wakeGrace`. The lid watchdog
    /// also accepts a fresh stopped file so it can distinguish a clean stop from losing contact.
    static func current(from data: Data?, now: Date, wokeAt: Date? = nil, includingStopped: Bool = false) -> FancurveStatus? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard var status = try? decoder.decode(FancurveStatus.self, from: data),
              (includingStopped || status.state != .stopped), status.curve?.isValid ?? true,
              abs(now.timeIntervalSince1970 - status.updated) <= staleAfter || waking(status.updated, now: now, wokeAt: wokeAt)
        else { return nil }
        status.v2 = (try? decoder.decode(StatusV2.self, from: data)).flatMap { $0.version >= 2 ? $0 : nil }
        status.who = try? decoder.decode(Who.self, from: data)
        return status
    }

    /// A file written before the wake, read within `wakeGrace` of it.
    static func waking(_ updated: Double, now: Date, wokeAt: Date?) -> Bool {
        guard let wokeAt else { return false }
        let since = now.timeIntervalSince(wokeAt)
        return since >= 0 && since < wakeGrace && updated <= wokeAt.timeIntervalSince1970
    }

    static func load(now: Date, wokeAt: Date? = nil, includingStopped: Bool = false) -> FancurveStatus? {
        current(from: DaemonFile.read(path, limit: 64 << 10), now: now, wokeAt: wokeAt, includingStopped: includingStopped)
    }

    /// Every fan stays with Apple because Apple already spins it at least as fast as the curve.
    var appleIsHigher: Bool { !fans.isEmpty && fans.allSatisfy(\.byApple) }
    /// Who has the fans while fancurve does not drive the ones it would (`fans_by`, PROTOCOL.md: Status file). nil while
    /// it drives them or is not asked to, from older daemons, which do not say, and for a word this app does not know:
    /// then the app goes by `fans` and `reason`, as before. Never worked out here from the errors and the SMC's modes.
    var fansBy: FansBy? { who?.fansBy }
    /// With `.macos`: when fancurve tries again, as Unix time; nil when the status does not say.
    var fansByUntil: Double? { who?.until }
    /// fancurve leaves every fan to macOS: a fan's limits look wrong (with `Ftst`, or no fan has any), or macOS does not
    /// give them up. Without `fans_by` also when every fan says it is not driven (`noFanDriven`).
    var fansWithApple: Bool { whoHasFans == .limits || whoHasFans == .macos }
    /// `fansBy`, or `limits` for a status without the word whose every fan says it is not driven (`noFanDriven`): what
    /// the panel's card and the notification say.
    var whoHasFans: FansBy? { fansBy ?? (noFanDriven ? .limits : nil) }
    /// Every fan says fancurve does not drive it, its limits never read right (`no_limits`, in error): fancurve's own
    /// word for each fan, not worked out from the SMC. A fancurve that says `fans_by` says `limits` then; this covers
    /// a status written between its cycles without the word.
    var noFanDriven: Bool { !fans.isEmpty && fans.allSatisfy { $0.noLimits && $0.error } }
    var isSafetyMaximum: Bool {
        reason == .emergency || reason == .sensors || (reason != .lid && (curve.map { level > $0.topLevel } ?? false))
    }
    /// False with the Apple profile, which leaves the fans to macOS.
    var profileRunsFans: Bool { v2 == nil || curve != nil }
    /// The daemon reports which target won while a closed-lid safeguard controls the fans.
    private var suspendsManual: Bool {
        guard let v2 else { return false }
        if v2.lidControlsFans { return reason != .manual }
        return v2.isDark || v2.isQuiet
    }

    var manual: StatusV2.Manual? { v2.flatMap { $0.manual.active && !suspendsManual ? $0.manual : nil } }
    var manualSuspended: Bool { v2?.manual.active == true && suspendsManual }
    /// fancurve drives the fans above Apple's own speed (a curve level, or max cooling), or the chip is hot: macOS
    /// alone, for the seconds of a service update, would let them drop while the heat is there. The average, the
    /// reading while it warms up; hot from where fancurve keeps the Mac awake.
    var heatHoldsServiceUpdate: Bool {
        isSafetyMaximum || (curve != nil && level > 0) || (average ?? reading ?? 0) >= StatusV2.KeepAwake.hotAt
    }

    /// For the log: the level and the temperature behind `heatHoldsServiceUpdate`.
    var heatDetail: String {
        let temperature = (average ?? reading).map { String(format: "%.1f °C", $0) } ?? "none"
        return " (level \(level), \(average != nil ? "average" : "reading") \(temperature))"
    }
}

extension FancurveStatus.Fan {
    private enum CodingKeys: String, CodingKey { case byApple, error, notTurning, noLimits, byNobody }

    /// In an extension, so the memberwise initializer stays.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        byApple = try container.decode(Bool.self, forKey: .byApple)
        error = try container.decode(Bool.self, forKey: .error)
        notTurning = (try? container.decodeIfPresent(Bool.self, forKey: .notTurning)) == true
        noLimits = (try? container.decodeIfPresent(Bool.self, forKey: .noLimits)) == true
        byNobody = (try? container.decodeIfPresent(Bool.self, forKey: .byNobody)) == true
    }
}

/// The fields PROTOCOL.md adds to the status file in version 2.
struct StatusV2: Decodable, Sendable, Equatable {
    enum PowerSource: String, Decodable, Sendable { case ac, battery }
    struct EnergyMode: Decodable, Sendable, Equatable {
        var error: String?
        /// The `powermode` read back for each source, -1 when unknown.
        var ac: Int?
        var battery: Int?
        private enum CodingKeys: String, CodingKey { case error, ac, battery }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            error = try? container?.decode(String.self, forKey: .error)
            ac = try? container?.decode(Int.self, forKey: .ac)
            battery = try? container?.decode(Int.self, forKey: .battery)
        }

        /// The mode macOS reports for `source`: 0 Automatic, 1 Low Power, 2 High Power; nil when it is not known.
        func mode(on source: PowerSource) -> Int? {
            (source == .ac ? ac : battery).flatMap { $0 >= 0 ? $0 : nil }
        }
    }
    /// Whether each power source has High Power: macOS has `powermode` there (Automatic, Low Power, High Power), or only
    /// `lowpowermode` (Automatic, Low Power), as on a 16" M1 Pro. A value that is not a boolean reads as not known.
    struct EnergyHighPower: Decodable, Sendable, Equatable {
        var ac: Bool?
        var battery: Bool?
        private enum CodingKeys: String, CodingKey { case ac, battery }
        init(ac: Bool? = nil, battery: Bool? = nil) { (self.ac, self.battery) = (ac, battery) }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            ac = try? container?.decode(Bool.self, forKey: .ac)
            battery = try? container?.decode(Bool.self, forKey: .battery)
        }

        /// true or false as fancurve read it on `source`; nil before its first read or where macOS reports no mode.
        func has(on source: PowerSource) -> Bool? { source == .ac ? ac : battery }
    }
    struct Manual: Decodable, Sendable, Equatable {
        var active: Bool
        var percent: Int
        var until: Double?
    }
    struct KeepAwake: Decodable, Sendable, Equatable {
        /// The average from which fancurve keeps the Mac awake (PROTOCOL.md).
        static let hotAt = 68.0
        var enabled: Bool
        var active: Bool
    }
    /// Quiet during a call: fancurve holds it until `until` unless the app renews it.
    struct Quiet: Decodable, Sendable, Equatable {
        var active: Bool
        var until: Double?
        /// Unix time quiet's Low Power step started; nil when it is not on, and in daemons from before it.
        var lowPowerSince: Double?
    }
    /// The running daemon's version and build, as the app's own at the time it was built.
    struct Service: Decodable, Sendable, Equatable {
        var version: String
        var build: Int

        /// A lower version, or the same one (or one that is not numbers, like "dev") with a lower build.
        func isOlder(than app: AppVersion) -> Bool {
            if let mine = AppVersion.numbers(version), let its = AppVersion.numbers(app.version), mine != its {
                return mine.lexicographicallyPrecedes(its)
            }
            return build < app.build
        }
    }
    /// Who the fans wait for on the way down. The process's pid is never read: the app shows no pids.
    struct Descent: Decodable, Sendable, Equatable {
        enum Reason: String, Sendable {
            case processBusy = "process_busy", processDone = "process_done", chipCool = "chip_cool", noProcess = "no_process"
        }
        struct Process: Decodable, Sendable, Equatable {
            var name: String
            var hint: String?
            /// "Gradle daemon" when the daemon tells what the process is, else its name.
            var label: String { hint.flatMap { $0.isEmpty ? nil : $0 } ?? name }
        }
        var reason: Reason
        var process: Process?

        private enum CodingKeys: String, CodingKey { case reason, process }
        /// A reason this app does not know reads as nobody to name.
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            reason = (try? container?.decode(String.self, forKey: .reason)).flatMap(Reason.init) ?? .noProcess
            process = reason == .noProcess ? nil : try? container?.decode(Process.self, forKey: .process)
        }
    }
    /// The lid as fancurve reads it every 10 s; each field nil when it cannot be read (PROTOCOL.md, The lid closed).
    struct Lid: Decodable, Sendable, Equatable {
        var closed: Bool?
        /// AppleClamshellCausesSleep: false also while any process holds a sleep mask, not only with a display.
        var causesSleep: Bool?
        /// pmset disablesleep.
        var sleepDisabled: Bool?

        private enum CodingKeys: String, CodingKey { case closed, causesSleep, sleepDisabled }
        init(closed: Bool? = nil, causesSleep: Bool? = nil, sleepDisabled: Bool? = nil) {
            (self.closed, self.causesSleep, self.sleepDisabled) = (closed, causesSleep, sleepDisabled)
        }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            closed = try? container?.decode(Bool.self, forKey: .closed)
            causesSleep = try? container?.decode(Bool.self, forKey: .causesSleep)
            sleepDisabled = try? container?.decode(Bool.self, forKey: .sleepDisabled)
        }
    }
    /// Who holds a power source's energy mode in place of the user's choice.
    struct LidAwake: Decodable, Sendable, Equatable {
        var enabled: Bool
        var armed: Bool
        var regime: Bool
        var level: Int
        var latched: Bool
        var threshold: Int
        var trip: LidTrip?
        var blocked: String?
        var sleptAt: Double?
        /// When the wake that ended that sleep came; an older fancurve sends none.
        var wokeAt: Double?
        var sleptForHeat: Bool?

        static let recentWindow: TimeInterval = 900

        /// `sleptAt`, the time to show, while the Mac woke from that sleep less than 15 minutes ago.
        func recentSleep(at now: Date) -> Double? {
            sleptAt.flatMap { (0..<Self.recentWindow).contains(now.timeIntervalSince1970 - (wokeAt ?? $0)) ? $0 : nil }
        }
    }

    struct LidGuard: Decodable, Sendable, Equatable {
        enum Step: String, Decodable, Sendable {
            case idle, asking, lowPower = "low_power", sleep, shutdown, unknown

            init(from decoder: Decoder) throws {
                self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
            }
        }

        struct Acted: Decodable, Sendable, Equatable {
            var action: Step
            var reason: String
            /// The daemon confirmed that it turned on Low Power in this episode.
            var lowPower: Bool
            var time: Double
            var wokeAt: Double?

            func describesSleep(at start: Double, wokeAt wake: Double?) -> Bool {
                action == .sleep && (time == start || (wokeAt != nil && wokeAt == wake))
            }

            func isRecent(at now: Date) -> Bool {
                let reportable = action == .sleep || action == .shutdown || (action == .lowPower && lowPower)
                return reportable && (0..<LidAwake.recentWindow).contains(now.timeIntervalSince1970 - (wokeAt ?? time))
            }
        }

        var enabled: Bool
        var state: Step
        var askingSince: Double?
        var held: Bool
        var sleepDisabled: Bool
        var acted: Acted?

        var controlsFans: Bool { [.asking, .lowPower, .sleep, .shutdown].contains(state) }
    }

    struct LidTrip: Decodable, Sendable, Equatable {
        var reason: String
        var time: Double
    }

    struct EnergyOverride: Decodable, Sendable, Equatable {
        struct Owner: Decodable, Sendable, Equatable {
            enum By: String, Decodable, Sendable { case quiet }
            var by: By
            /// The mode that comes back when the owner lets go; the mode in effect once `released`.
            var after: Int
            /// The owner has let go of this source: the mode was changed outside fancurve, or chosen in the app (`choice`).
            var released: Bool?
            /// The mode the user chose with `energy-mode`, kept or waiting on this source; nil when there is none.
            var choice: Int?
            /// The mode the call holds here, 0 Automatic or 1 Low Power; nil once `released`, and in daemons that only held Automatic.
            var mode: Int?
        }
        var ac: Owner?
        var battery: Owner?

        private enum CodingKeys: String, CodingKey { case ac, battery }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            ac = try? container?.decode(Owner.self, forKey: .ac)
            battery = try? container?.decode(Owner.self, forKey: .battery)
        }

        /// The owner still holding `source`; nil when nobody does, also after it let go.
        func owner(of source: PowerSource) -> Owner? {
            (source == .ac ? ac : battery).flatMap { $0.released == true ? nil : $0 }
        }
    }
    struct Event: Decodable, Sendable, Equatable {
        static let manualOffMaxCooling = "manual_off_max_cooling"
        var seq: Int
        var type: String
        var time: Double
    }

    var version: Int
    var powerSource: PowerSource
    var profile: Profile
    var profileAc: Profile
    var profileBattery: Profile
    var energyModePending: EnergyMode?
    var energyMode: EnergyMode?
    /// Absent in the daemons from before 9 Dec 2026, which knew only `powermode`.
    var energyHighPower: EnergyHighPower?
    var manual: Manual
    var keepAwake: KeepAwake
    var event: Event?
    /// Power Nap (DarkWake): absent in older version 2 daemons.
    var dark: Bool?
    /// Absent in the daemons that do not know the `quiet` command.
    var quiet: Quiet?
    /// Absent in the daemons from before the app could tell their build.
    var service: Service?
    /// nil unless the curve drives the fans above Apple's level; absent in the daemons that come down in one jump.
    var descent: Descent?
    var energyOverride: EnergyOverride?
    /// "battery_low": the Mac would be kept awake, but the battery is at 20 % or less.
    var keepAwakeBlocked: String?
    /// °C, the hottest plausible battery sensor; absent without one and in daemons from before 13 Dec 2026.
    var batteryTemp: Double?
    /// Absent on a Mac without a lid and in daemons from before 13 Dec 2026.
    var lid: Lid?
    var lidAwake: LidAwake?
    var lidGuard: LidGuard?
    var lastShutdown: LidTrip?

    var lidControlsFans: Bool { lidAwake?.regime == true || lidGuard?.controlsFans == true }

    var isDark: Bool { dark == true }
    var keepAwakeBatteryLow: Bool { keepAwakeBlocked == "battery_low" }
    var isQuiet: Bool { quiet?.active == true }

    func profile(for source: PowerSource) -> Profile { source == .ac ? profileAc : profileBattery }
}

/// The app's CFBundleShortVersionString and CFBundleVersion (scripts/bundle.sh), to tell an older fan service.
struct AppVersion: Sendable, Equatable {
    var version: String
    var build: Int

    /// nil outside the app bundle (`swift run`, the tests): then no service counts as older.
    static let bundle: AppVersion? = {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = (info?["CFBundleVersion"] as? String).flatMap(Int.init) else { return nil }
        return AppVersion(version: version, build: build)
    }()

    /// "0.10.2" → [0, 10, 2], "1.0" → [1]; nil when a part is not a number.
    static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        var numbers = parts.compactMap(\.self)
        while numbers.count > 1, numbers.last == 0 { numbers.removeLast() }
        return numbers
    }
}

enum Format {
    static let english = Locale(identifier: "en_US")
    /// The language the panel runs in: "4,000" and "72.5" in English, "72,5" in Italian, French and German. English
    /// where the bundle has no strings (the tests).
    static let locale: Locale = {
        let bundle = Bundle.main
        let localized = ["strings", "stringsdict"].contains { bundle.url(forResource: "Localizable", withExtension: $0) != nil }
        return localized ? Locale(identifier: bundle.preferredLocalizations.first ?? "en") : english
    }()

    /// A whole number for the text. Int(_:) stops the app on a value past Int's range or not finite, and the files
    /// fancurve writes are read as they are: an absurd value becomes the nearest bound, not a crash.
    static func whole(_ value: Double, in range: ClosedRange<Double> = -1e9...1e9) -> Int {
        value.isFinite ? Int(min(max(value, range.lowerBound), range.upperBound).rounded()) : 0
    }

    static func rpm(_ value: Double, _ locale: Locale = locale) -> String {
        whole(value).formatted(.number.locale(locale))
    }

    /// "4,000 rpm"
    static func speed(_ value: Double) -> String { String(localized: "\(rpm(value)) rpm") }

    /// "3,765–4,300 rpm": the fans at different speeds, the slowest and the fastest.
    static func speedRange(_ low: Double, _ high: Double) -> String {
        String(localized: "\(rpm(low))–\(rpm(high)) rpm", comment: "The speeds of the fans: the slowest and the fastest")
    }

    static func temperature(_ value: Double, _ locale: Locale = locale) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }

    /// "2:10"
    static func clock(_ seconds: Double) -> String {
        let total = whole(seconds, in: 0...1e9)
        return "\(total / 60):" + (total % 60 < 10 ? "0" : "") + "\(total % 60)"
    }

    /// The number goes in as text: no grouping, whatever the language.
    static func seconds(_ value: Int) -> String { String(localized: "\(String(value)) s", comment: "Seconds, abbreviated") }
    static func minutes(_ value: Int) -> String { String(localized: "\(String(value)) min", comment: "Minutes, abbreviated") }

    /// 180 → "3 min", 45 → "45 s"
    static func duration(_ seconds: Double) -> String {
        let total = whole(seconds)
        return total >= 60 && total % 60 == 0 ? minutes(total / 60) : Self.seconds(total)
    }

    static func degrees(_ value: Double) -> String { "\(whole(value))" }

    /// "58:12", "1:00:00"
    static func countdown(_ seconds: Double) -> String {
        let total = whole(seconds, in: 0...1e9)
        guard total >= 3600 else { return clock(Double(total)) }
        return "\(total / 3600):" + String(format: "%02d:%02d", total % 3600 / 60, total % 60)
    }

    /// "14:20"
    static func time(_ date: Date, _ calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    /// "Tue", "mar", "mar.", "Di."
    static func weekday(_ date: Date, _ calendar: Calendar = .current) -> String {
        var named = calendar
        named.locale = locale
        return named.shortWeekdaySymbols[(calendar.component(.weekday, from: date) + 6) % 7]
    }

    /// "Tue 16:42"
    static func dayTime(_ date: Date, _ calendar: Calendar = .current) -> String {
        weekday(date, calendar) + " " + time(date, calendar)
    }

    /// "Tue 1 Dec"
    static func day(_ date: Date, _ calendar: Calendar = .current) -> String {
        var named = calendar
        named.locale = locale
        let parts = calendar.dateComponents([.day, .month], from: date)
        let month = named.shortMonthSymbols[((parts.month ?? 1) + 11) % 12]
        return String(localized: "\(weekday(date, calendar)) \(parts.day ?? 1) \(month)", comment: "Weekday, day of the month, month")
    }

    /// 95 → "1 h 35 min", 1500 → "1 d 1 h"
    static func span(minutes: Double) -> String {
        let total = max(1, Int(minutes.rounded()))
        let days = total / 1440, hours = total % 1440 / 60, rest = total % 60
        if days > 0 { return String(localized: "\(days) d \(hours) h", comment: "Days and hours, abbreviated") }
        if hours == 0 { return Self.minutes(rest) }
        return rest > 0
            ? String(localized: "\(hours) h \(rest) min", comment: "Hours and minutes, abbreviated")
            : String(localized: "\(hours) h", comment: "Hours, abbreviated")
    }

    /// 45 → "running for 45 s", 11_545 → "running for 3 h 12 min"
    static func runningFor(_ seconds: Double) -> String {
        let total = whole(seconds.rounded(.down), in: 0...1e9)
        let span = total < 60 ? Self.seconds(total) : span(minutes: Double(total / 60))
        return String(localized: "running for \(span)")
    }

    static func watts(_ value: Double) -> String { temperature(value) + " W" }

    /// "—" below 0.05 Wh, "3.4 Wh", "42 Wh", "1.25 kWh"
    static func energy(_ wattHours: Double) -> String {
        if wattHours < 0.05 { return "—" }
        if wattHours < 10 { return temperature(wattHours) + " Wh" }
        if wattHours < 1000 { return "\(Int(wattHours.rounded())) Wh" }
        return (wattHours / 1000).formatted(.number.precision(.fractionLength(2)).locale(locale)) + " kWh"
    }

    /// "—", "42 min", "3.5 h", "1.2 d"
    static func onTop(minutes: Int) -> String {
        if minutes <= 0 { return "—" }
        if minutes < 60 { return Self.minutes(minutes) }
        if minutes < 1440 { return String(localized: "\(temperature(Double(minutes) / 60)) h", comment: "Hours with a decimal, abbreviated") }
        return String(localized: "\(temperature(Double(minutes) / 1440)) d", comment: "Days with a decimal, abbreviated")
    }

    /// `locale`: English for the guard's log. French says Go and Mo.
    static func memory(bytes: Double, _ locale: Locale = locale) -> String {
        let english = locale == Self.english
        let megabytes = bytes / 1_048_576
        if megabytes >= 1024 {
            return temperature(megabytes / 1024, locale) + " " + (english ? "GB" : String(localized: "GB", comment: "Gigabytes"))
        }
        return "\(Int(megabytes.rounded())) " + (english ? "MB" : String(localized: "MB", comment: "Megabytes"))
    }

    static func cpu(_ percent: Double) -> String {
        percent >= 100 ? "\(Int(percent.rounded()))%" : temperature(percent) + "%"
    }
}
