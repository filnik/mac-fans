import Foundation
import IOKit.ps
import ServiceManagement
import SystemConfiguration

/// What the SMC says, for the problem report: raw values, nil where a read failed.
struct SMCSummary: Sendable, Equatable {
    struct Fan: Sendable, Equatable {
        var minimum: Float?
        var maximum: Float?
        var actual: Float?
        var target: Float?
        /// The mode key's raw value: 0 automatic, 1 manual, 3 automatic held by macOS, -1 not readable.
        var mode: Int32
    }

    /// false when the SMC could not be opened: nothing else is known.
    var open = true
    /// "F0md" or "F0Md"; nil when the Mac has neither.
    var modeKey: String?
    /// -1 on a Mac without the key.
    var ftst: Int32 = -1
    /// -1 when not readable.
    var fanCount: Int32 = 0
    var fans: [Fan] = []
    /// The chip sensors found, and how many of them give a real temperature.
    var sensors = 0
    var answering = 0
    var hottest: SensorReading?
}

/// The lines of a crash report the problem report keeps: no identifiers, no paths, no other processes.
struct CrashSummary: Sendable, Equatable {
    var process: String
    var date: Date
    var exception: String
    var termination: String
    var frames: [String]
    /// The fields of the report that were not in the shape of one of its codes, and so are not above.
    var omitted = 0

    static let frameLimit = 15

    /// What crash reports say in `termination.indicator`: a signal as libc names it ("Abort trap: 6"), or one of these.
    private static let indicators = Set((1..<NSIG).map { String(cString: strsignal($0)) }
        + ["Library missing", "Symbol missing", "Invalid Page", "Taskgated Invalid Signature"])

    /// A name out of a crash report, with only the characters the names of images and symbols are made of.
    private static func plain(_ text: String, limit: Int) -> String {
        String(text.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "_ ().,:+-".contains($0)) }.prefix(limit))
    }

    /// From a JSON crash report (.ips, version 2: a header line, then the report). nil when it isn't one.
    static func parse(_ text: String, process: String, date: Date) -> CrashSummary? {
        guard let newline = text.firstIndex(of: "\n"),
              let report = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any]
        else { return nil }
        let exception = report["exception"] as? [String: Any] ?? [:]
        let termination = report["termination"] as? [String: Any] ?? [:]
        let threads = report["threads"] as? [[String: Any]] ?? []
        let images = report["usedImages"] as? [[String: Any]] ?? []
        let crashed = (report["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
            ?? threads.first { $0["triggered"] as? Bool == true }
        guard !exception.isEmpty || crashed != nil else { return nil }

        // These lines are not in a code block, and the file is not ours: each field is a code in its shape, or it is
        // left out and counted.
        var omitted = 0
        func code(_ value: Any?, _ known: (String) -> Bool) -> String? {
            guard let value else { return nil }
            if let text = value as? String, known(text) { return text }
            omitted += 1
            return nil
        }
        var kind = code(exception["type"]) { $0.wholeMatch(of: /EXC_[A-Z0-9_]{1,28}/) != nil } ?? "unknown"
        if let signal = code(exception["signal"], { $0.wholeMatch(of: /SIG[A-Z0-9]{2,8}/) != nil }) { kind += " (\(signal))" }
        let address = /[A-Z][A-Z0-9_]{1,39}(?: at 0x[0-9a-fA-F]{1,16}(?: -> 0x[0-9a-fA-F]{1,16} \(possible pointer authentication failure\))?)?/
        if let subtype = code(exception["subtype"], { $0.wholeMatch(of: address) != nil }) { kind += ", \(subtype)" }
        var reason = [String]()
        if let namespace = code(termination["namespace"], { $0.wholeMatch(of: /[A-Z][A-Z0-9_]{1,31}/) != nil }) {
            reason.append("Namespace \(namespace)")
        }
        if let number = termination["code"] {
            if let number = number as? Int { reason.append("Code \(number)") } else { omitted += 1 }
        }
        if let indicator = code(termination["indicator"], indicators.contains) { reason.append(indicator) }

        let frames = (crashed?["frames"] as? [[String: Any]] ?? []).prefix(frameLimit).enumerated().map { index, frame in
            let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0] : nil }
            // Only the file name of the image: its path can be in the user's folder.
            let file = image?["name"] as? String ?? (image?["path"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
            let name = file.map { plain($0, limit: 64) }.flatMap { $0.isEmpty ? nil : $0 } ?? "???"
            let symbol = (frame["symbol"] as? String).map { plain($0, limit: 160) }.flatMap { $0.isEmpty ? nil : $0 }
            let place = symbol.map { "\($0) + \(frame["symbolLocation"] as? Int ?? 0)" } ?? "\(frame["imageOffset"] as? Int ?? 0)"
            return String(index).padding(toLength: 4, withPad: " ", startingAt: 0)
                + name.padding(toLength: max(22, name.count + 1), withPad: " ", startingAt: 0) + place
        }
        return CrashSummary(
            process: process, date: date, exception: kind, termination: reason.isEmpty ? "unknown" : reason.joined(separator: ", "),
            frames: frames, omitted: omitted)
    }
}

/// What could identify the user or the Mac, so the scrubber can take it out wherever it shows up.
struct ReportIdentity: Sendable, Equatable {
    var user = ""
    var fullName = ""
    var home = ""
    /// The computer name, the local host name and the host name.
    var hosts: [String] = []
}

/// The latest crash of one of the two programs, as far as this user can see.
enum CrashFinding: Sendable, Equatable {
    case crash(CrashSummary)
    case none(process: String)
    /// The folder can't be listed by this user.
    case unreadable(process: String, folder: String)
    /// A report that isn't JSON, or is too big.
    case unparsable(process: String, date: Date)
}

/// Everything the report is made of, read once when the sheet opens.
struct DiagnosticInputs: Sendable, Equatable {
    var app = ""
    var macOS = ""
    var model = ""
    var chip = ""
    var power = ""
    var service = ""
    var running = ""
    var status: String?
    /// The fields of the status file that are not among the ones the report carries.
    var statusOmitted = 0
    var settings: String?
    var smc: SMCSummary?
    var log: [String]?
    var crashes: [CrashFinding] = []
    var selectedCrash: CrashSummary?
    var identity = ReportIdentity()
}

/// Where the report reads from: the system in the app, fixed values in the tests.
struct DiagnosticSources: Sendable {
    /// CFBundleShortVersionString and CFBundleVersion.
    var info: @Sendable () -> (version: String?, build: String?)
    var macOS: @Sendable () -> String
    var sysctl: @Sendable (String) -> String?
    /// nil when macOS doesn't say.
    var onBattery: @Sendable () -> Bool?
    var service: @Sendable () -> (state: ServiceState, legacy: Bool)
    /// A whole bounded file. For .ips, one extra byte distinguishes a larger report with a readable header.
    var read: @Sendable (_ path: String, _ limit: Int) -> Data?
    /// The last `bytes` bytes of a file.
    var tail: @Sendable (_ path: String, _ bytes: Int) -> Data?
    /// The files of a folder and when each last changed; nil when the folder can't be listed.
    var list: @Sendable (_ folder: String) -> [(name: String, modified: Date)]?
    var smc: @Sendable () async -> SMCSummary?
    var identity: @Sendable () -> ReportIdentity
    var now: @Sendable () -> Date
    var home: String

    static func live(smc: @escaping @Sendable () async -> SMCSummary?) -> DiagnosticSources {
        DiagnosticSources(
            info: {
                let info = Bundle.main.infoDictionary
                return (info?["CFBundleShortVersionString"] as? String, info?["CFBundleVersion"] as? String)
            },
            macOS: {
                let version = ProcessInfo.processInfo.operatingSystemVersion
                return "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
            },
            sysctl: { name in
                var size = 0
                guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
                var buffer = [UInt8](repeating: 0, count: size)
                guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
                return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            },
            onBattery: {
                guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                      let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return nil }
                return (type as String) == kIOPSBatteryPowerValue
            },
            service: {
                let legacy = FanService.isLegacy()
                let status = SMAppService.daemon(plistName: FanService.plistName).status
                return (ServiceState.make(status: status, embedded: FanService.isEmbedded(), legacy: legacy), legacy)
            },
            read: { path, limit in
                path.hasSuffix(".ips") ? CrashIncident.readFile(path, limit: limit) : DaemonFile.read(path, limit: limit)
            },
            tail: { path, bytes in
                guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
                defer { try? handle.close() }
                guard let end = try? handle.seekToEnd(), (try? handle.seek(toOffset: end - min(end, UInt64(bytes)))) != nil else { return nil }
                return try? handle.readToEnd()
            },
            list: { folder in
                let keys: Set<URLResourceKey> = [.contentModificationDateKey]
                guard let urls = try? FileManager.default.contentsOfDirectory(
                    at: URL(fileURLWithPath: folder, isDirectory: true), includingPropertiesForKeys: Array(keys)) else { return nil }
                return urls.map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast) }
            },
            smc: smc,
            identity: {
                var hosts = [SCDynamicStoreCopyComputerName(nil, nil) as String?, SCDynamicStoreCopyLocalHostName(nil) as String?]
                var name = [UInt8](repeating: 0, count: 256)
                if gethostname(&name, name.count) == 0 { hosts.append(String(decoding: name.prefix { $0 != 0 }, as: UTF8.self)) }
                return ReportIdentity(user: NSUserName(), fullName: NSFullUserName(), home: NSHomeDirectory(), hosts: hosts.compactMap { $0 })
            },
            now: { .now },
            home: NSHomeDirectory())
    }
}

/// The problem report: plain text the user reads in full before anything leaves the Mac. It holds no processes, no
/// history and nothing that identifies the user or the Mac; `scrub` runs over the whole text last, in case.
enum DiagnosticReport {
    static let header = "Fan Monitor problem report: generated on the user’s Mac and reviewed by the user before sending."
    static let logPath = "/var/log/fancurve.log"
    static let logLines = 300
    static let crashDays = 7.0

    /// Off the main thread: a few small files, the end of the log and one SMC scan.
    static func gather(_ sources: DiagnosticSources, selectedCrash: CrashSummary? = nil) async -> DiagnosticInputs {
        let now = sources.now()
        let info = sources.info()
        var inputs = DiagnosticInputs()
        inputs.app = info.version.map { "Fan Monitor \($0)" + (info.build.map { " (build \($0))" } ?? "") }
            ?? "Fan Monitor, version unknown (not run from the app bundle)"
        inputs.macOS = sources.macOS() + (sources.sysctl("kern.osversion").map { " (\($0))" } ?? "")
        inputs.model = sources.sysctl("hw.model") ?? "unknown"
        inputs.chip = sources.sysctl("machdep.cpu.brand_string") ?? "unknown"
        inputs.power = sources.onBattery().map { $0 ? "battery" : "power adapter" } ?? "unknown"
        let service = sources.service()
        inputs.service = installed(service.state, legacy: service.legacy)
        let status = sources.read(FancurveStatus.path, 64 << 10)
        inputs.running = running(status, now: now)
        let reportable = status.map { statusText(String(decoding: $0, as: UTF8.self)) }
        inputs.status = reportable?.text
        inputs.statusOmitted = reportable?.omitted ?? 0
        inputs.settings = sources.read(FanService.settingsPath, 4096).map { String(decoding: $0, as: UTF8.self) }
        inputs.smc = await sources.smc()
        let bytes = 256 << 10
        inputs.log = sources.tail(logPath, bytes).map { lastLines($0, count: logLines, partial: $0.count >= bytes) }
        inputs.selectedCrash = selectedCrash
        inputs.crashes = selectedCrash == nil ? [("FanMonitor", sources.home + "/Library/Logs/DiagnosticReports"), ("fancurve", "/Library/Logs/DiagnosticReports")]
            .map { process, folder in crash(process, folder: folder, sources: sources, now: now) } : []
        inputs.identity = sources.identity()
        return inputs
    }

    // MARK: The text

    /// The whole report, scrubbed. `full: false` keeps only the short sections, for a URL that has to stay short.
    static func text(_ inputs: DiagnosticInputs, description: String, full: Bool = true) -> String {
        var out = [header, "", "## What happened"]
        let described = description.trimmingCharacters(in: .whitespacesAndNewlines)
        out.append(described.isEmpty ? "Not described." : described)
        if let crash = inputs.selectedCrash { out += ["", "## Reported crash"] + crashLines(.crash(crash)) }
        out += ["", "## App", "- \(inputs.app)"]
        out += ["", "## Mac", "- macOS \(inputs.macOS)", "- Model: \(inputs.model)", "- Chip: \(inputs.chip)", "- Power: \(inputs.power)"]
        out += ["", "## Fan service", "- Installed: \(inputs.service)", "- Running: \(inputs.running)"]
        if full {
            out += ["", "## Daemon status (\(FancurveStatus.path))"]
            out += inputs.status.map { $0 == statusNotJSON ? [$0] : block($0, "json") } ?? ["Not readable."]
            out += omitted(inputs.statusOmitted)
            out += ["", "## Daemon settings (\(FanService.settingsPath))"]
            out += inputs.settings.map { block($0.split(whereSeparator: \.isNewline).filter(reportableSetting).joined(separator: "\n")) } ?? ["Not readable: fancurve uses its defaults."]
        }
        out += ["", "## SMC (read only)"] + smcLines(inputs.smc)
        if full {
            out += ["", "## Daemon log (last \(logLines) lines of \(logPath))"]
            out += inputs.log.map { $0.isEmpty ? ["Empty."] : block(DaemonLog.reportable($0).joined(separator: "\n")) } ?? ["Not readable."]
            if !inputs.crashes.isEmpty { out += ["", "## Recent crashes (last \(Int(crashDays)) days)"] }
            for finding in inputs.crashes { out += crashLines(finding) }
        }
        return scrub(out.joined(separator: "\n") + "\n", inputs.identity)
    }

    /// The issue title: the first line of the description, and the Mac. Scrubbed before it is cut: half an
    /// identifier no longer looks like one.
    static func title(_ inputs: DiagnosticInputs, description: String) -> String {
        let line = description.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let first = scrub(line, inputs.identity)
        let summary = first.isEmpty ? "Problem report" : first.count > 80 ? String(first.prefix(79)) + "…" : first
        return summary + scrub(" (\(inputs.model), macOS \(inputs.macOS))", inputs.identity)
    }

    static func fileName(_ now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "Fan Monitor report \(formatter.string(from: now)).txt"
    }

    static func installed(_ state: ServiceState, legacy: Bool) -> String {
        if legacy { return "with install.sh (\(FanService.legacyPlist))" }
        switch state {
        case .unavailable: return "no (this build has no fancurve inside, and install.sh’s service isn’t there)"
        case .legacy: return "with install.sh (\(FanService.legacyPlist))"
        case .notInstalled: return "no"
        case .needsApproval: return "by Fan Monitor (SMAppService), waiting for approval in Login Items & Extensions"
        case .enabled: return "by Fan Monitor (SMAppService), enabled"
        }
    }

    static func running(_ data: Data?, now: Date) -> String {
        guard let data else { return "no (\(FancurveStatus.path) is missing or unreadable)" }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let age = (object?["updated"] as? Double).map { "status written \(duration(now.timeIntervalSince1970 - $0)) ago" }
            ?? "status without a time"
        if FancurveStatus.current(from: data, now: now) != nil { return "yes, \(age)" }
        return object?["state"] as? String == "stopped" ? "no, the status says stopped (\(age))" : "no, \(age)"
    }

    static let statusNotJSON = "Not valid JSON: left out, because it could name a process."

    /// What a field of the status may hold, besides null.
    private indirect enum StatusField: Sendable {
        case number, flag
        /// One of fancurve's words, or a sensor's key: "process_busy", "TVD0".
        case code
        /// A text in this shape, whole.
        case text(String)
        case list(StatusField)
        case object([String: StatusField])
    }

    /// The fields `status_json` writes in fancurve.c, each with its kind of value. `descent.process` is not here: it
    /// names the process behind the fans.
    private static let statusFields: [String: StatusField] = {
        let modes = StatusField.object(["ac": .number, "battery": .number])
        let override = StatusField.object(["by": .code, "after": .number, "released": .flag, "choice": .number, "mode": .number])
        return [
            "version": .number, "pid": .number, "updated": .number, "state": .code, "warming": .flag, "warm_readings": .number,
            "average": .number, "reading": .number, "sensor": .code, "failed_readings": .number, "level": .number,
            "curve_level": .number, "target_rpm": .number, "reason": .code, "down_in": .number, "down_to_rpm": .number,
            "down_hold": .number,
            "curve": .object([
                "thresholds": .list(.number), "rpm": .list(.number), "rpm_fans": .list(.list(.number)), "hysteresis": .number, "hold": .number, "hold_far": .number,
                "emergency_on": .number, "emergency_off": .number, "step": .number, "step_slow": .number, "hold_last": .number,
                "busy_cpu": .number,
            ]),
            "fans": .list(.object(["by_apple": .flag, "error": .flag, "not_turning": .flag, "no_limits": .flag, "by_nobody": .flag])),
            "fans_by": .code, "fans_by_until": .number,
            "power_source": .code, "profile": .code, "profile_ac": .code, "profile_battery": .code,
            "energy_mode": .object(["ac": .number, "battery": .number, "error": .text(DaemonLog.energyError)]),
            "energy_high_power": .object(["ac": .flag, "battery": .flag]),
            "manual": .object(["active": .flag, "percent": .number, "until": .number]),
            "keep_awake": .object(["enabled": .flag, "active": .flag]), "dark": .flag,
            "quiet": .object(["active": .flag, "until": .number, "low_power_since": .number]),
            "descent": .object(["reason": .code]),
            "energy_override": .object(["ac": override, "battery": override]),
            "keep_awake_blocked": .code, "energy_mode_pending": modes,
            "battery_temp": .number, "lid": .object(["closed": .flag, "causes_sleep": .flag, "sleep_disabled": .flag]),
            "lid_awake": .object(["enabled": .flag, "armed": .flag, "regime": .flag, "level": .number, "latched": .flag,
                                  "threshold": .number, "trip": .object(["reason": .code, "time": .number]), "blocked": .code,
                                  "slept_at": .number, "woke_at": .number,
                                  "slept_for_heat": .flag]),
            "lid_guard": .object([
                "enabled": .flag, "state": .text("idle|asking|low_power|sleep|shutdown"),
                "asking_since": .number, "held": .flag, "sleep_disabled": .flag,
                "acted": .object([
                    "action": .text("low_power|sleep|shutdown"),
                    "reason": .text("average|battery|battery_rising|max_cooling|answer"),
                    "low_power": .flag, "time": .number, "woke_at": .number,
                ]),
            ]),
            "last_shutdown": .object(["time": .number, "reason": .code]),
            "service": .object(["version": .text(DaemonLog.version), "build": .number]),
            "event": .object(["seq": .number, "type": .code, "time": .number]),
        ]
    }()

    /// The status file written again from the fields in `statusFields` alone, keys sorted, and how many others it had:
    /// a key that is not there, or a value of another kind, never reaches the report. A file that does not parse
    /// cannot be checked, so none of it goes in.
    static func statusText(_ text: String) -> (text: String, omitted: Int) {
        var omitted = 0
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let kept = reportable(object, .object(statusFields), &omitted) else { return (statusNotJSON, 0) }
        return (json(kept), omitted)
    }

    /// The value as far as the field may hold it; nil when it may not. `omitted` counts what was left out inside it.
    private static func reportable(_ value: Any, _ field: StatusField, _ omitted: inout Int) -> Any? {
        if value is NSNull { return value }
        switch field {
        case .number: return (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 }
        case .flag: return (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0 : nil }
        case .code: return (value as? String).flatMap { $0.wholeMatch(of: /[A-Za-z0-9_]{0,24}/) == nil ? nil : $0 }
        case .text(let shape):
            return (value as? String).flatMap { $0.range(of: "^(?:\(shape))$", options: .regularExpression) == nil ? nil : $0 }
        case .list(let item):
            guard let array = value as? [Any] else { return nil }
            let kept = array.compactMap { reportable($0, item, &omitted) }
            omitted += array.count - kept.count
            return kept
        case .object(let fields):
            guard let object = value as? [String: Any] else { return nil }
            var kept = [String: Any]()
            for (key, item) in object {
                if let field = fields[key], let value = reportable(item, field, &omitted) { kept[key] = value } else { omitted += 1 }
            }
            return kept
        }
    }

    /// JSON of what `reportable` kept: its strings need no escape.
    private static func json(_ value: Any) -> String {
        switch value {
        case let object as [String: Any]: "{" + object.keys.sorted().map { "\"\($0)\":" + json(object[$0] as Any) }.joined(separator: ",") + "}"
        case let array as [Any]: "[" + array.map(json).joined(separator: ",") + "]"
        case let text as String: "\"\(text)\""
        case let number as NSNumber: CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
        default: "null"
        }
    }

    /// "(3 fields omitted)", or nothing.
    private static func omitted(_ count: Int) -> [String] {
        count > 0 ? ["(\(count) \(count == 1 ? "field" : "fields") omitted)"] : []
    }

    private static func reportableSetting(_ line: Substring) -> Bool {
        if let match = line.wholeMatch(of: /profile_(?:ac|battery)=(.+)/) { return Profile(rawValue: String(match.1)) != nil }
        return line.wholeMatch(of: /(?:keep_awake|pending_powermode_(?:ac|battery))=[01]/) != nil
            || line.wholeMatch(of: /(?:user|saved)_powermode_(?:ac|battery)=(?:-1|[012])/) != nil
            || line.wholeMatch(of: /call_powermode_(?:ac|battery)=(?:-1|[01])/) != nil
    }

    /// The last `count` whole lines; `partial` drops the first one, cut by reading from the middle of the file.
    static func lastLines(_ data: Data, count: Int, partial: Bool) -> [String] {
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if partial, !lines.isEmpty { lines.removeFirst() }
        if lines.last == "" { lines.removeLast() }
        return Array(lines.suffix(count))
    }

    /// The newest `<process>-….ips` changed in the last 7 days.
    static func latest(_ files: [(name: String, modified: Date)], process: String, now: Date) -> (name: String, modified: Date)? {
        files.filter {
            $0.name.hasPrefix(process + "-") && $0.name.hasSuffix(".ips") && now.timeIntervalSince($0.modified) <= crashDays * 86_400
        }
        .max { $0.modified < $1.modified }
    }

    private static func crash(_ process: String, folder: String, sources: DiagnosticSources, now: Date) -> CrashFinding {
        guard let files = sources.list(folder) else { return .unreadable(process: process, folder: folder) }
        guard let file = latest(files, process: process, now: now) else { return .none(process: process) }
        guard let data = sources.read(folder + "/" + file.name, 4 << 20), data.count <= 4 << 20,
              let summary = CrashSummary.parse(String(decoding: data, as: UTF8.self), process: process, date: file.modified)
        else { return .unparsable(process: process, date: file.modified) }
        return .crash(summary)
    }

    private static func smcLines(_ smc: SMCSummary?) -> [String] {
        guard let smc else { return ["Not read."] }
        guard smc.open else { return ["- The SMC could not be opened."] }
        func number(_ value: Float?) -> String {
            guard let value else { return "unreadable" }
            // A value past any fan speed goes in as the SMC gave it: Int(_:) stops the app on one it cannot hold.
            return value.isFinite && abs(value) < 1e9 ? String(Int(value.rounded())) : "\(value)"
        }
        func mode(_ value: Int32) -> String {
            switch value {
            case 0: "0 (automatic)"
            case 1: "1 (manual)"
            case 3: "3 (automatic, held by macOS)"
            case -1: "unreadable"
            default: "\(value) (unknown)"
            }
        }
        var lines = [
            "- Mode key: " + (smc.modeKey ?? "none (neither F0md nor F0Md)"),
            "- Ftst: " + (smc.ftst == -1 ? "not on this Mac" : smc.ftst < 0 ? "unreadable" : String(smc.ftst)),
            "- Fans: " + (smc.fanCount < 0 ? "unreadable" : String(smc.fanCount)),
        ]
        for (index, fan) in smc.fans.enumerated() {
            lines.append("  - Fan \(index + 1): minimum \(number(fan.minimum)), maximum \(number(fan.maximum)), "
                + "actual \(number(fan.actual)), target \(number(fan.target)) rpm; mode \(mode(fan.mode))")
        }
        lines.append("- Chip sensors: \(smc.sensors) found, \(smc.answering) with a reading")
        lines.append("- Hottest: " + (smc.hottest.flatMap { sensor in sensor.value.map { "\(sensor.key), \(Format.temperature($0, Format.english)) °C" } } ?? "none"))
        return lines
    }

    private static func crashLines(_ finding: CrashFinding) -> [String] {
        switch finding {
        case .none(let process): return ["- \(process): none"]
        case .unreadable(let process, let folder): return ["- \(process): \(folder) is not readable by this user"]
        case .unparsable(let process, let date): return ["- \(process): a crash on \(stamp(date)), in a format Fan Monitor can’t read"]
        case .crash(let crash):
            return ["", "### \(crash.process), \(stamp(crash.date))", "- Exception: \(crash.exception)", "- Termination: \(crash.termination)"]
                + omitted(crash.omitted) + block(crash.frames.joined(separator: "\n"))
        }
    }

    private static func block(_ text: String, _ language: String = "text") -> [String] {
        ["```" + language, text.trimmingCharacters(in: .newlines), "```"]
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// "12 s", "5 min", "3 h", "2 days"
    static func duration(_ seconds: Double) -> String {
        let total = Format.whole(seconds)
        if abs(total) < 120 { return "\(total) s" }
        if abs(total) < 7200 { return "\(total / 60) min" }
        if abs(total) < 172_800 { return "\(total / 3600) h" }
        return "\(total / 86_400) days"
    }

    // MARK: Scrubbing

    /// Takes out of the text whatever could identify the user or the Mac. It runs over the whole report last, so it
    /// also covers the description and anything a source returned that it shouldn't have.
    static func scrub(_ text: String, _ identity: ReportIdentity) -> String {
        var text = text
        // Persistent identifiers: the value goes, the key stays to show something was there.
        text = replace(
            text,
            #"(?im)("?\b(?:crashReporterKey|sleepWakeUUID|bootSessionUUID|deviceIdentifierForVendor|incident_id|slice_uuid|"#
                + #"IOPlatformSerialNumber|IOPlatformUUID|Provisioning UDID|Hardware UUID|Serial Number(?: \(system\))?)"?\s*[:=]|"#
                + #""incident"\s*:).*$"#,
            "$1 <removed>")
        text = replace(text, #"\\?/Users\\?/(?!Shared\b)[^/\\\s"'<>:,;()\[\]]+"#, "~")
        if identity.home.count > 1 { text = text.replacingOccurrences(of: identity.home, with: "~") }
        // Replace whole words, matching sample-host.local before sample-host.
        let names = Set(identity.hosts).filter { !$0.isEmpty }.map { ($0, "<computer name>") }
            + [(identity.fullName, "<user>"), (identity.user, "<user>")].filter { !$0.0.isEmpty }
        for (name, placeholder) in names.sorted(by: { $0.0.count > $1.0.count }) {
            text = replace(text, #"(?i)(?<!\w)"# + NSRegularExpression.escapedPattern(for: name) + #"(?!\w)"#, placeholder)
        }
        text = replace(text, #"\b[\w.-]+\.local\b"#, "<computer name>")
        text = replace(text, #"(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, "<email>")
        text = replace(text, #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#, "<uuid>")
        // The provisioning UDID of Apple silicon: chip id, then ECID.
        text = replace(text, #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b"#, "<udid>")
        text = replace(text, #"\b[0-9A-Fa-f]{16,}\b"#, "<hex>")
        text = replace(text, #"\b[0-9A-Fa-f]{2}(?:[:-][0-9A-Fa-f]{2}){5}\b"#, "<mac address>")
        text = replace(text, #"\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b"#, "<ip>")
        text = replace(text, #"(?i)(?<![\w:])(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}(?![\w:])"#, "<ip>")
        text = replace(text, #"(?i)(?<![\w:])(?:[0-9a-f]{1,4}:){1,6}:(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,5})?(?:%\w+)?(?![\w:])"#, "<ip>")
        // Apple serial numbers: 10 to 12 capitals and digits, with both.
        text = replace(text, #"\b(?=[A-Z]*[0-9])(?=[0-9]*[A-Z])[A-Z0-9]{10,12}\b"#, "<serial>")
        return text
    }

    private static func replace(_ text: String, _ pattern: String, _ template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}

/// A new issue on GitHub, filled in from the report. Nothing is sent: the browser opens the page and the user
/// submits it there.
enum GitHubIssue {
    static let new = "https://github.com/filnik/mac-fans/issues/new"
    /// GitHub refuses longer URLs (about 8 KB).
    static let limit = 8000
    static let clipboardNote = "The full report is on the clipboard: paste it below."

    struct Link: Sendable, Equatable {
        var url: URL
        /// The report didn't fit: the URL has the short one, and the full one goes to the clipboard.
        var needsClipboard: Bool
    }

    static func link(title: String, full: String, short: String, limit: Int = limit) -> Link {
        if let url = url(title, full), url.absoluteString.utf8.count <= limit { return Link(url: url, needsClipboard: false) }
        let body = { (count: Int) in clipboardNote + "\n\n" + String(short.prefix(count)) + (count < short.count ? "…" : "") }
        // The longest beginning of the short report that fits.
        var low = 0, high = short.count
        while low < high {
            let middle = (low + high + 1) / 2
            if let url = url(title, body(middle)), url.absoluteString.utf8.count <= limit { low = middle } else { high = middle - 1 }
        }
        return Link(url: url(title, body(low)) ?? URL(string: new)!, needsClipboard: true)
    }

    private static func url(_ title: String, _ body: String) -> URL? {
        URL(string: "\(new)?title=\(encode(title))&body=\(encode(body))")
    }

    /// Everything but the unreserved ASCII characters, so `+`, `&` and `#` reach GitHub as they are.
    private static func encode(_ text: String) -> String {
        text.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }
}
