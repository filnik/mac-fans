import Foundation

/// The lines of fancurve's log the problem report may carry: fancurve's own messages, fields in their shape; the rest is counted.
enum DaemonLog {
    private static let profile = "apple|moderate|aggressive"
    private static let source = "ac|battery"
    private static let fanMode = "on automatic|in MANUAL|in an unreadable state"
    /// fancurve's ring files by name, never a path, and the steps on one that can fail.
    private static let ring = #"(?:temps-5s|temps-1m|fans-5s|fans-1m|events|procs-1m)\.ring"#
    private static let step = "open|read|migration|create|write"
    /// "dev" from source, or the release's number as install.sh and release.sh take it from bundle.sh.
    static let version = #"dev|\d[\d.]{0,15}"#
    private static let settingsFolder = NSRegularExpression.escapedPattern(for: "/Library/Application Support/fancurve")
    private static let runFolder = "/var/run"
    private static let temperature = #"-?\d{1,4}\.\d °C"#
    /// The system's own error messages (strerror), and what it says for a number it has none for.
    private static let systemError: String = {
        let messages = Set((1...200).compactMap { strerror($0).map { String(cString: $0) } }.filter { !$0.hasPrefix("Unknown error") })
        return messages.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|") + #"|Unknown error: \d{1,5}"#
    }()
    static let energyError = "powermode [0-2] not in effect on (?:\(source))|no powermode for (?:\(source))|pmset -g custom failed|pmset failed"
        + "|pmset timed out|cannot save settings"
    private static let smc = #"(?:no fans \(FNum missing or 0\): sensors, history and processes only"#
        + #"|fan mode key not found \(neither F0md nor F0Md\): fans stay with Apple"#
        + #"|mode in F0[mM]d \(now -?\d{1,3}\), (?:without Ftst: direct manual|Ftst NOT readable: handled as if it were 1"#
        + #"|with Ftst: macOS holds the fans, unlocked with Ftst))"#
        + #"; live sensors -?\d{1,4} of -?\d{1,4} \(off -?\d{1,4}, faulty -?\d{1,4}\)"#
    private static let action = #"maximum \((?:sensors unreadable|emergency|heavy load)\)|manual at \d{1,3} %"#
        + #"|automatic(?: \(profile (?:"# + profile + #")\))?|\d{1,6} rpm"#

    /// One of these words, or nothing.
    private static func maybe(_ choices: String...) -> String {
        "(?:" + choices.map(NSRegularExpression.escapedPattern).joined(separator: "|") + ")?"
    }

    /// fancurve.c's logf_ formats, word for word, with what each `%s` may hold; a test fails when fancurve.c has one that is not here.
    static let formats: [(format: String, fields: [String])] = [
        ("history %s: %s failed (%s), retrying every minute", [ring, step, systemError]),
        ("history %s: now holds %u records, the %u it had are kept", [ring]),
        ("history %s: back to normal", [ring]),
        ("cannot write %s/settings: after a restart the previous settings come back", [settingsFolder]),
        ("live sensors dropped to %d (were %d): the SMC gives 0 on sensors that used to answer, reading not valid", []),
        ("live sensors back to %d (reference %d)", []),
        ("fan %d is NOT held at maximum and Ftst cannot be cleared: NOBODY drives it (now %s). Retrying every cycle; if it lasts, restart the Mac", [fanMode]),
        ("fan %d: held at maximum again", []),
        ("Ftst does NOT return to 0: macOS does not take the fans back. Holding them in manual at maximum and retrying Ftst every cycle", []),
        ("Ftst back to 0: fans to Apple", []),
        ("macOS holds the fans: requesting unlock (Ftst to 1) and retrying for %d s", []),
        ("cannot write Ftst", []),
        ("macOS does not give up the fans: they stay with Apple, retrying in %d minutes%s", [maybe(" (could NOT give them all back)")]),
        ("macOS does not give up the fans and they are needed at maximum: no pause, retrying every cycle", []),
        ("cannot keep the Mac awake (assertion refused)", []),
        ("chip hot: keeping the Mac awake", []),
        ("no longer keeping the Mac awake", []),
        ("cannot write %s/fancurve.json: the Fan Monitor app will not see the state", [runFolder]),
        ("power mode (%s): changed outside fancurve to powermode %d: left as it is", [source]),
        ("power mode (%s): powermode %d, was %d", [source]),
        ("power mode: %s", [energyError]),
        ("power mode: back to normal%s", [""]),
        ("idle sleep refused: Ftst cannot be cleared and a fan is NOT held at maximum", []),
        ("the Mac is going to sleep: fans to Apple", []),
        ("the Mac is going to sleep with Ftst at 1 and a fan NOT held at maximum: NOBODY drives it until wake", []),
        ("the Mac is going to sleep: Ftst cannot be cleared, fans left in manual at maximum", []),
        ("the Mac is going to sleep: could NOT give all the fans back to Apple", []),
        ("full wake", []),
        ("full wake (control had already resumed)", []),
        ("woke after %.0f s of sleep: resuming", []),
        ("the announced sleep did not arrive: resuming", []),
        ("profile %s (%s)", [profile, "battery|charger"]),
        ("chip sensors: %d%s", [maybe(" (scan still incomplete)")]),
        ("fans found: %d", []),
        ("quiet ended: nobody renewed it, everything goes back as it was", []),
        ("manual ended: time ran out", []),
        ("manual off: chip at %.0f °C, fans at maximum", []),
        ("fans to Apple: unlock removed (Ftst to 0)", []),
        ("fan %d: write failed, now %s", [fanMode]),
        ("fan %d: driven again", []),
        ("with Ftst at 1 a fan does not take the target, or its mode cannot be read or set: giving all of them back to Apple (Ftst to 0) and retrying", []),
        ("the SMC has not answered for a minute: reopening the connection", []),
        ("AppleSMC cannot be reopened: exiting, launchd restarts me", []),
        ("battery at %d %%: not keeping the Mac awake on battery", []),
        ("%s, %s -> %s, rpm %s%s%s%s%s%s%s", [
            "average pending|average " + temperature, "sensors unreadable|reading " + temperature + #" \([A-Za-z0-9-]{4}\)"#, action,
            #"-?\d{1,6}(?:/-?\d{1,6}){1,9}"#, maybe(" (Apple keeps them higher: they stay with Apple)"), maybe(" (written)"),
            maybe(" (macOS does not give them up: they stay with Apple)", " (waiting for macOS to give them up)"),
            maybe(" (Power Nap: manual suspended)", " (Power Nap: moderate curve)"),
            maybe(" (quiet: manual suspended)", " (quiet: curve suspended)"),
            maybe(" (the process behind the heat is still at work: holding)", " (the process behind the heat is done: coming down)"),
        ]),
        ("the requirement for Fan Monitor cannot be read: only root can send commands", []),
        ("%s/client-requirement ignored: it must be a file that only root can write", [settingsFolder]),
        ("commands enabled for the pinned client", []),
        ("%s/client-requirement ignored: it is not a code requirement", [settingsFolder]),
        ("the signature checks cannot start: only root can send commands", []),
        ("socket %s cannot be opened (%s): the Fan Monitor app will not be able to send commands", [#"/var/run/fancurve\.sock"#, systemError]),
        ("profile for %s: %s", ["the battery|the charger", profile]),
        ("manual off: a profile was chosen", []),
        ("manual at %d %% for %d s", []),
        ("manual at %d %% until you turn it off", []),
        ("manual off", []),
        ("keeping the Mac awake while hot: on", []),
        ("keeping the Mac awake while hot: off", []),
        ("power mode chosen for %s: powermode %d", ["both sources|the battery|the charger"]),
        ("quiet for a call: fans to Apple and automatic power mode, until the app renews it", []),
        ("quiet ended: everything goes back as it was", []),
        ("--log with another file ignored: as root the log is %s", [#"/var/log/fancurve\.log"#]),
        ("AppleSMC cannot be opened", []),
        ("fan count not readable", []),
        ("a fancurve is already running (the service or a copy started by hand): exiting", []),
        ("fancurve %s (build %d)", [version]),
        ("start: %d fans, %d chip sensors%s%s", [
            maybe(" (scan incomplete, retrying every minute)"),
            maybe("; sleep notifications unavailable: handing the fans back before launchd retries"),
        ]),
        ("SMC: %s", [smc]),
        ("start: Ftst is not 0 and the fans are in manual at maximum: holding them there until Ftst clears", []),
        ("start: the Mac is not fully awake (Power Nap), or macOS does not say: Power Nap rules until the full wake", []),
        ("fan %d: could NOT put it back on automatic, now %s", [fanMode]),
        ("Ftst stayed at 1: fans left in manual at maximum. If I do not start again, reboot the Mac", []),
        ("Ftst stayed at 1 and fan %d is NOT at maximum: NOBODY drives it. Reboot the Mac", []),
        ("stopped: fans on automatic", []),
        ("stopped with errors: check with 'fans'", []),
        ("stopped in quiet: restoring the previous power mode", []),
        ("stopped: restoring the power mode found before", []),
    ]

    /// A printf format as a pattern; a conversion it does not know, or a `%s` without a field, matches nothing.
    static func pattern(_ format: String, _ fields: [String]) -> String {
        var out = "", fields = fields[...], rest = format[...]
        while let percent = rest.firstIndex(of: "%") {
            out += NSRegularExpression.escapedPattern(for: String(rest[..<percent]))
            rest = rest[rest.index(after: percent)...]
            let conversions: [(String, String?)] = [
                ("%", "%"), ("s", fields.first.map { "(?:\($0))" }), ("d", #"-?\d{1,7}"#), ("u", #"\d{1,7}"#), (".0f", #"-?\d{1,7}"#),
                (".1f", #"-?\d{1,5}\.\d"#),
            ]
            guard let (conversion, pattern) = conversions.first(where: { rest.hasPrefix($0.0) }), let pattern else { return "(?!)" }
            if conversion == "s" { fields = fields.dropFirst() }
            out += pattern
            rest = rest.dropFirst(conversion.count)
        }
        return out + NSRegularExpression.escapedPattern(for: String(rest))
    }

    /// "06/12 09:00:01 " as logf_ stamps every line, then one of the formats, and nothing else.
    private static let known: NSRegularExpression? = {
        let messages = formats.map { "(?:" + pattern($0.format, $0.fields) + ")" }.joined(separator: "|")
        return try? NSRegularExpression(pattern: #"\A\d{2}/\d{2} \d{2}:\d{2}:\d{2} (?:"# + messages + #")\z"#)
    }()

    static func isKnown(_ line: String) -> Bool {
        // fancurve's longest line is under 300 characters.
        guard line.utf16.count <= 400, let known else { return false }
        return known.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    /// The known lines as they are; each run of others becomes one line that says how many they were.
    static func reportable(_ lines: [String]) -> [String] {
        var out: [String] = [], others = 0
        func count() {
            if others > 0 { out.append("(\(others) other \(others == 1 ? "line" : "lines") omitted)") }
            others = 0
        }
        for line in lines {
            if isKnown(line) {
                count()
                out.append(line)
            } else {
                others += 1
            }
        }
        count()
        return out
    }
}
