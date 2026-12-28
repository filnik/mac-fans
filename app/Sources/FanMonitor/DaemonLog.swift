import Foundation

/// The lines of fancurve's log the problem report may carry: fancurve's own messages, fields in their shape; the rest is counted.
enum DaemonLog {
    private static let profile = "apple|moderate|aggressive"
    private static let source = "ac|battery"
    /// MODE_NAME in fancurve.c.
    private static let modeName = "Automatic|Low Power|High Power"
    private static let fanMode = "on automatic|in MANUAL|in an unreadable state"
    /// fancurve's ring files by name, never a path, and the steps on one that can fail.
    private static let ring = #"(?:temps-5s|temps-1m|fans-5s|fans-1m|events|procs-1m|power-1m)\.ring"#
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
    static let energyError = "powermode [0-2] not in effect on (?:\(source))|no powermode for (?:\(source))|no high power on (?:\(source))"
        + "|pmset -g custom failed|pmset failed"
        + "|pmset timed out|cannot save settings"
    private static let smc = #"(?:no fans \(FNum missing or 0\): sensors, history and processes only"#
        + #"|fan mode key not found \(neither F0md nor F0Md\): fans stay with Apple"#
        + #"|mode in F0[mM]d \(now -?\d{1,3}\), (?:without Ftst: direct manual|Ftst NOT readable: handled as if it were 1"#
        + #"|with Ftst: macOS holds the fans, unlocked with Ftst))"#
        + #"; live sensors -?\d{1,4} of -?\d{1,4} \(off -?\d{1,4}, faulty -?\d{1,4}\)"#
    /// IOPMrootDomain's System Capabilities as fancurve writes them (caps_text).
    private static let capabilities = #"\d{1,10}, graphics (?:on|off)|not readable"#
    /// A reading of the lid or of pmset (flag_text).
    private static let yesNo = "yes|no|not readable"
    /// " (N more times in the last M min)" after a line that would repeat (repeat_more), or nothing.
    private static let more = #"(?: \(\d{1,7} more times in the last \d{1,7} min\))?"#
    /// Why the first read after a start did what it did with a source's power mode (energy_start_line).
    private static let startReason = #"adopted as the choice: a call had saved powermode [0-2], and macOS has neither it nor Automatic"#
        + #"|adopted as the choice: changed in System Settings while fancurve was stopped \(the choice was powermode [0-2]\)"#
        + #"|a call is on: (?:Automatic|Low Power) until it ends|a call is on: Low Power, the choice made in the app, until it ends|the choice, in effect|no choice made: left as it is"#
        + #"|the choice powermode [0-2] was not confirmed before the stop: writing it"#
        + #"|putting back powermode [0-2], saved before a call|writing powermode [0-2]"#
        + #"|powermode 2 \(High Power\) is not on this Mac: (?:Automatic in its place, in effect|writing Automatic in its place)"#
    private static let action = #"maximum \((?:sensors unreadable|emergency|closed lid|heavy load)\)|manual at \d{1,3} %"#
        + #"|automatic(?: \(profile (?:"# + profile + #")\))?|(?:\d{1,6}|-)(?:/(?:\d{1,6}|-)){0,9} rpm"#

    /// A field the report never carries: the name of the process behind the heat stays on the Mac (PROTOCOL.md, "The
    /// log"), so its lines are always counted among the others.
    private static let never = "(?!)"
    private static let powerSource = "battery|charger"

    /// One of these words, or nothing.
    private static func maybe(_ choices: String...) -> String {
        "(?:" + choices.map(NSRegularExpression.escapedPattern).joined(separator: "|") + ")?"
    }

    /// Closed-lid guard details go through the status schema in Report a Problem.
    static let localOnlyFormats = [
        "lid guard: power mode (%s) changed outside fancurve to powermode %d",
        "lid guard: power mode (%s) back to %s",
        "lid guard: closed-lid cooling off",
        "lid guard: closed-lid cooling on",
        "lid guard: Keep Awake selected",
        "lid guard: asking (%s)",
        "dev: lid guard: Low Power (logged only) (%s)",
        "lid guard: Low Power requested (%s)",
        "lid guard: sleep requested (%s)",
        "lid guard: shutdown requested (%s)",
        "lid guard: stopped asking for sleep after temperatures returned to normal",
        "lid guard: %s",
    ]

    /// fancurve.c's logf_ formats, word for word, with what each `%s` may hold; a test fails when fancurve.c has one that is not here.
    static let formats: [(format: String, fields: [String])] = [
        ("history %s: %s failed (%s), retrying every minute", [ring, step, systemError]),
        ("history %s: now holds %u records, the %u it had are kept", [ring]),
        ("history %s: back to normal", [ring]),
        ("history power-1m.ring: wall clock moved backwards, restarting minute sampling", []),
        ("cannot write %s/settings (%s): after a restart the previous settings come back", [settingsFolder, systemError]),
        ("%s/settings written again", [settingsFolder]),
        ("live sensors dropped to %d (were %d): the SMC gives 0 on sensors that used to answer, reading not valid", []),
        ("live sensors back to %d (reference %d)", []),
        ("fan %d is NOT held at maximum and Ftst cannot be cleared: NOBODY drives it (now %s, for %.0f s). Retrying every cycle; if it lasts, restart the Mac", [fanMode]),
        ("fan %d: held at maximum again", []),
        ("Ftst does NOT return to 0: macOS does not take the fans back. Holding them in manual at maximum and retrying Ftst every cycle", []),
        ("Ftst back to 0: fans to Apple", []),
        ("macOS holds the fans: requesting unlock (Ftst to 1) and retrying for %d s", []),
        ("cannot write Ftst", []),
        ("macOS does not give up the fans: they stay with Apple, retrying in %d minutes%s%s", [maybe(" (could NOT give them all back)"), more]),
        ("macOS kept the fans %d times in a row over %.0f min: %s", ["now they are not needed|now they are driven"]),
        ("macOS does not give up the fans and they are needed at maximum: no pause, retrying every cycle", []),
        ("cannot keep the Mac awake (assertion refused)", []),
        ("chip hot: keeping the Mac awake", []),
        ("chip hot: keeping the Mac awake (average %.1f °C, %.0f °C or more for %d s)", []),
        ("no longer keeping the Mac awake", []),
        ("no longer keeping the Mac awake (average under %.0f °C for %d s)", []),
        ("cannot write %s/fancurve.json (%s): the Fan Monitor app will not see the state", [runFolder, systemError]),
        ("%s/fancurve.json written again after %.0f s", [runFolder]),
        ("power mode (%s): changed outside fancurve to powermode %d: left as it is", [source]),
        ("power mode (%s): powermode %d, was %d", [source]),
        ("power mode: %s", [energyError]),
        ("power mode: macOS does not announce its changes (error %u): read once a minute", []),
        ("power mode: back to normal after %d passes with errors in %.0f s", []),
        ("power mode (%s): pmset timed out writing powermode %d (attempt %d): tried again at the next read, in %.0f s", [source]),
        ("power mode (%s): powermode %d in effect after %d attempts (%d timed out) in %.0f s", [source]),
        ("power mode (%s): stopped writing powermode %d after %d attempts (%d timed out) in %.0f s: %s", [
            source, #"macOS refused it|powermode [0-2] is wanted now|macOS already has the mode wanted now \(powermode [0-2]\)"#,
        ]),
        ("power mode (%s) at start: macOS has powermode %d: %s", [source, startReason]),
        ("power mode (%s): this Mac has no High Power: lowpowermode, Automatic or Low Power", [source]),
        ("power mode (%s): this Mac has High Power: powermode, Automatic, Low Power or High Power", [source]),
        ("idle sleep refused: Ftst cannot be cleared and a fan is NOT held at maximum%s", [more]),
        ("idle sleep allowed again; requests refused: %d in %.0f min", []),
        ("the Mac is going to sleep: fans to Apple", []),
        ("the Mac is going to sleep with Ftst at 1 and a fan NOT held at maximum: NOBODY drives it until wake", []),
        ("the Mac is going to sleep: Ftst cannot be cleared, fans left in manual at maximum", []),
        ("the Mac is going to sleep: could NOT give all the fans back to Apple", []),
        ("full wake: System Capabilities %s at the notification", [capabilities]),
        ("full wake (control had already resumed): System Capabilities %s at the notification", [capabilities]),
        ("CPU back after %.0f s: resuming (video %s)", ["on|off"]),
        ("woke after %.0f s of sleep: Power Nap rules until the full wake (System Capabilities %s)", [capabilities]),
        ("the announced sleep did not arrive: Power Nap rules until the full wake (System Capabilities %s)", [capabilities]),
        ("IOPMConnection %s failed: relying on legacy sleep notifications and clocks", [
            "lookup|creation|registration|acknowledgement|DarkWake delivery",
        ]),
        ("an unannounced sleep of %.0f s: restarting fan control%s", [maybe(" (handback failed)")]),
        ("PreventSystemSleep on AC: resuming in DarkWake after %.0f s (System Capabilities 9)", []),
        ("System Capabilities %s, %.1f s after the %s", [capabilities, "start|full-wake notification"]),
        ("System Capabilities still %s %d s after the %s", [capabilities, "start|full-wake notification"]),
        ("Power Nap rules end: a command from the app (System Capabilities %s)", [capabilities]),
        ("profile %s (%s)", [profile, powerSource]),
        ("power source: %s -> %s, profile %s as before", [powerSource, powerSource, profile]),
        ("power source: %s -> %s, profile %s (was %s)", [powerSource, powerSource, profile, profile]),
        ("a reading of %.1f °C (%s) took the average to %.1f °C, the next one back to %.1f °C (first threshold %.0f °C): fans not started%s", [
            "[A-Za-z0-9-]{4}", more,
        ]),
        ("behind the heat: %s, pid %d, %.0f %% CPU: the fans hold while it is at work", [never]),
        ("behind the heat: %s has exited: the fans no longer wait for it", [never]),
        ("behind the heat: %s, pid %d, is done (%.0f %% CPU): the fans no longer wait for it", [never]),
        ("behind the heat: nobody to name any more: %s was a short burst", [never]),
        ("behind the heat: nobody to name any more: %s is done and nothing else is busy enough", [never]),
        ("stopping: signal %d", []),
        ("chip sensors: %d%s", [maybe(" (scan still incomplete)")]),
        ("fans found: %d", []),
        // (9 Dec 2026) each fan's limits, which its curve levels follow (PROTOCOL.md, Profiles)
        ("fan %d: %.0f to %.0f rpm: its curve levels run from %.0f to %.0f rpm", []),
        // (10 Dec 2026) the wrong ones at most once an hour, with the count of those not said
        ("fan %d: limits %.0f to %.0f rpm look wrong: it keeps %.0f to %.0f rpm, the last good ones%s", [more]),
        ("fan %d: limits %.0f to %.0f rpm look wrong: fancurve does not drive it until they are right%s", [more]),
        ("fan %d: limits not readable: it keeps %.0f to %.0f rpm, the last good ones%s", [more]),
        ("fan %d: limits not readable: fancurve does not drive it until they are%s", [more]),
        // (10 Dec 2026) with Ftst a fan without plausible limits keeps them all with Apple (PROTOCOL.md, Ftst)
        ("fans stay with Apple: fan %d has no plausible limits, and with Ftst fancurve drives all of them or none", []),
        ("every fan has plausible limits now: fancurve drives the fans", []),
        ("quiet ended: nobody renewed it, everything goes back as it was", []),
        ("manual ended: time ran out", []),
        ("manual off: chip at %.0f °C, fans at maximum", []),
        ("fans to Apple: unlock removed (Ftst to 0)", []),
        ("fan %d: write failed, now %s", [fanMode]),
        ("fan %d: no longer in error, now %s", [fanMode]),
        // (9 Dec 2026) a fan in manual that does not turn (PROTOCOL.md, "A fan that does not turn")
        ("fan %d is not turning: %.0f rpm for %.0f s in manual at %.0f rpm: its target goes to its maximum, %.0f rpm, until it turns%s", [more]),
        ("fan %d turns again: %.0f rpm after %.0f s", []),
        ("fan %d was not turning for %.0f s when fancurve let go of it: now %s", [fanMode]),
        ("fan %d was not turning for %.0f s, then %.0f s went by without a reading: counted again from now", []),
        ("with Ftst at 1 a fan does not take the target, or its mode cannot be read or set: giving all of them back to Apple (Ftst to 0) and retrying%s", [more]),
        ("the SMC has not answered for a minute: reopening the connection", []),
        ("AppleSMC cannot be reopened: exiting, launchd restarts me", []),
        ("battery at %d %%: not keeping the Mac awake on battery", []),
        ("battery charge not readable: not keeping the Mac awake on battery", []),
        ("%s, %s -> %s, rpm %s%s%s%s%s%s%s%s", [
            "average pending|average " + temperature, "sensors unreadable|reading " + temperature + #" \([A-Za-z0-9-]{4}\)"#, action,
            #"-?\d{1,6}(?:/-?\d{1,6}){1,9}"#, maybe(" (Apple keeps them higher: they stay with Apple)"), maybe(" (written)"),
            maybe(
                " (a fan has no plausible limits: with Ftst they all stay with Apple)",
                " (macOS does not give them up: they stay with Apple)", " (waiting for macOS to give them up)"),
            maybe(" (Power Nap: manual suspended)", " (Power Nap: moderate curve)"),
            maybe(" (quiet: manual suspended)", " (quiet: curve suspended)"),
            maybe(" (profile apple: coming down one level at a time before the fans go back to Apple)"),
            maybe(
                " (the process behind the heat is still at work: holding)", " (the process behind the heat is done: coming down)",
                " (the process behind the heat is still at work, but the chip is cool: coming down)"),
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
        ("quiet for a call: fans to Apple and automatic power mode, for %d s unless the app renews it", []),
        ("quiet for a call: fans to Apple and power mode no higher than Automatic, for %d s unless the app renews it", []),
        ("quiet: power mode (%s) from %s to %s until quiet ends", [source, modeName, modeName]),
        ("quiet: power mode (%s) from %s to Low Power, the choice made in the app", [source, modeName]),
        ("quiet: power mode (%s) back to %s, %s", [source, modeName, "the choice made meanwhile|the mode before quiet"]),
        ("quiet: average %.1f °C (%.0f °C or more): Low Power until quiet ends", []),
        ("quiet: reading %.1f °C (%s, %.0f °C or more): Low Power until quiet ends", ["[A-Za-z0-9-]{4}"]),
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
        ("start: System Capabilities %s: Power Nap rules until the full wake", [capabilities]),
        ("start: System Capabilities %s: full wake rules", [capabilities]),
        ("boot session id: %s", ["readable|NOT readable"]),
        ("lid: %s", [#"none on this Mac|closed|open|not known \(AppleClamshellState and MSLD disagree\)|not readable"#]),
        ("lid awake: assertion held", []),
        ("lid awake: assertion released", []),
        ("lid awake: assertion refused (%d)", []),
        ("lid awake: could not release assertion, retrying", []),
        ("lid awake: closed-lid cooling on", []),
        ("lid awake: closed-lid cooling off", []),
        ("lid awake: L%d (%s)", ["[a-z0-9_]{1,24}"]),
        ("lid awake: L1: temperatures back to normal", []),
        ("lid awake: L1 over: cool, with an external display", []),
        ("lid awake: L1: Low Power in effect", []),
        ("lid awake: L1: Low Power was already on", []),
        ("lid awake: L1: Low Power not in effect", []),
        ("lid awake: sleep asked%s: %s", [maybe(" (Dark Wake Thermal Emergency)"), "accepted|NOT permitted|refused"]),
        ("%s: sleep asked%s: %s", ["lid awake", maybe(" (Dark Wake Thermal Emergency)"), "accepted|NOT permitted|refused"]),
        ("lid awake: the sleep path failed", []),
        ("%s: the sleep path failed", ["lid awake"]),
        ("L3: /sbin/shutdown failed%s", [more]),
        ("L3: could not save lid_awake=0", []),
        ("L3: could not start /sbin/shutdown (%d)%s", [more]),
        ("L3: shutdown record not written", []),
        ("L3 runs /sbin/shutdown -h now (%s)%s", ["battery|battery_rising|max_cooling", more]),
        ("AppleClamshellCausesSleep: %s", [yesNo]),
        ("sleep disabled (pmset disablesleep): %s", [yesNo]),
        ("console user: %s", ["nobody|present|changed"]),
        ("battery temperature: %s", [#"TB[0-2]T|B0AT|none on this Mac|NOT readable \(no plausible value\)"#]),
        ("external display with the lid closed: %s (provisional reading)", ["yes|no"]),
        ("fancurve.err was %lld bytes: it is now fancurve.err.old and a new one starts", []),
        ("fancurve.err was %lld bytes and could not become fancurve.err.old (%s): emptied", [systemError]),
        ("%s was %lld bytes: it is now %s.old and a new one starts", [#"fancurve\.log"#, #"fancurve\.log"#]),
        ("%s was %lld bytes and could not become %s.old (%s): emptied", [#"fancurve\.log"#, #"fancurve\.log"#, systemError]),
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
                ("%", "%"), ("s", fields.first.map { "(?:\($0))" }), ("d", #"-?\d{1,10}"#), ("u", #"\d{1,7}"#), ("lld", #"-?\d{1,19}"#),
                // nan and inf: a fan's limits as the SMC gives them, when they are not numbers (fancurve.c, limits_check);
                // up to 39 digits, the largest float (3.4e38), which a wrong limit can be (10 Dec 2026)
                (".0f", #"(?:-?\d{1,39}|-?nan|-?inf)"#),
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
