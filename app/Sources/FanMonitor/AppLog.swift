import Foundation
import os

/// The app's lines in the unified log, which macOS keeps and trims: no file of ours grows. Subsystem: the bundle id;
/// one category per area. Only numbers, fixed codes and enum names are `.public`. Anything that comes from outside
/// (process and app names, paths, argv, error messages) stays private, the default. Never the user's or the Mac's name.
///   /usr/bin/log show --last 1d --predicate 'subsystem == "dev.neednerd.fanmonitor" AND process == "FanMonitor"' --info
enum AppLog {
    static let subsystem = Bundle.main.bundleIdentifier ?? "dev.neednerd.fanmonitor"
    /// Core Audio: read failures and the microphone's unknown state (S02).
    static let audio = Logger(subsystem: subsystem, category: "audio")
    /// Calls: the microphone in use and by which app (names from `CallApps`, a fixed list), the question, the answer
    /// and quiet asked, renewed and ended, each with its reason. Never what the microphone hears: the app never opens it.
    static let calls = Logger(subsystem: subsystem, category: "calls")
    /// The fan service: install, update, repair, remove, and the automatic update (S01).
    static let service = Logger(subsystem: subsystem, category: "service")
    /// Sparkle's checks, downloads and installs.
    static let updates = Logger(subsystem: subsystem, category: "updates")
    /// Talking to fancurve over its socket.
    static let daemon = Logger(subsystem: subsystem, category: "daemon")
    /// memguard, the other guard: only when what the app sees of it changes.
    static let memguard = Logger(subsystem: subsystem, category: "memguard")
    /// Keep awake: the choice, its end, a restore at launch and a refused assertion. Fixed codes only.
    static let awake = Logger(subsystem: subsystem, category: "awake")
    /// The charger: the one notification, as a fixed code, and the numbers when the battery takes over from a charger that
    /// gives nothing. Never the adapter's serial, maker or model.
    static let charger = Logger(subsystem: subsystem, category: "charger")
    /// Start-up: a second copy that gives way to the one already running, and Open at login.
    static let launch = Logger(subsystem: subsystem, category: "launch")
}

/// An error as fixed codes: its domain among the ones the app meets, and its number. The message stays out of the log.
struct LogCode: Sendable, Equatable, CustomStringConvertible {
    var domain: String
    var code: Int

    init(_ error: any Error) {
        let error = error as NSError
        code = error.code
        domain = Self.domains[error.domain] ?? "other"
    }

    private static let domains = [
        NSOSStatusErrorDomain: "OSStatus", NSPOSIXErrorDomain: "POSIX", NSCocoaErrorDomain: "Cocoa", NSURLErrorDomain: "URL",
        "SMAppServiceErrorDomain": "SMAppService", "com.apple.ServiceManagement": "ServiceManagement",
        "SUSparkleErrorDomain": "Sparkle",
    ]

    var description: String { "\(domain) \(code)" }
}

/// Failures that can come back at every read or every command: the first of each kind is logged, the rest counted, one
/// line every `every` seconds says how many there were since the line before, and the first success ends the run with
/// the totals. At most 16 kinds are told apart in a run; the others only add to the total.
struct FailureRun<Kind: Hashable & Sendable>: Sendable {
    enum Say: Equatable {
        /// The first failure of this kind in the run.
        case first
        /// `count` more since the last line, over `seconds`.
        case reminder(count: Int, seconds: Double)
        case quiet
    }

    struct Summary: Equatable {
        var total: Int
        var kinds: [Kind: Int]
        var seconds: Double
    }

    var every: Double
    private(set) var kinds: [Kind: Int] = [:]
    private var total = 0, unsaid = 0
    private var since: Double?, said = 0.0

    init(every: Double) { self.every = every }

    var isOpen: Bool { since != nil }

    mutating func failed(_ kind: Kind, now: Double) -> Say {
        if since == nil { (since, said) = (now, now) }
        total += 1
        if kinds[kind] == nil, kinds.count < 16 {
            kinds[kind] = 1
            return .first
        }
        if kinds[kind] != nil { kinds[kind, default: 0] += 1 }
        guard now - said >= every else {
            unsaid += 1
            return .quiet
        }
        let say = Say.reminder(count: unsaid + 1, seconds: now - said)
        (unsaid, said) = (0, now)
        return say
    }

    /// A success. The run it ends, if there was one.
    mutating func succeeded(now: Double) -> Summary? {
        guard let since else { return nil }
        let summary = Summary(total: total, kinds: kinds, seconds: now - since)
        self = FailureRun(every: every)
        return summary
    }
}

/// A value whose changes are logged, and nothing else: the first value seen counts as a change.
struct LogChanges<Value: Equatable & Sendable>: Sendable {
    private var last: Value?

    init() {}

    /// True when `value` differs from the last one given.
    mutating func changed(_ value: Value) -> Bool {
        guard last != value else { return false }
        last = value
        return true
    }
}

/// The spells of the microphone's "unknown" reading (S02): when it starts, from what, and how long it lasts.
struct UnknownSpells: Sendable {
    enum Change: Equatable {
        case entered(from: String)
        case left(to: String, seconds: Double)
    }

    private var since: Double?
    private var last: String?

    init() {}

    static func name(_ reading: MicrophoneReading) -> String {
        switch reading {
        case .free: "free"
        case .use: "in use"
        case .unknown: "unknown"
        }
    }

    mutating func update(_ reading: MicrophoneReading, now: Double) -> Change? {
        let name = Self.name(reading), previous = last ?? "none yet"
        defer { last = name }
        if reading == .unknown {
            guard since == nil else { return nil }
            since = now
            return .entered(from: previous)
        }
        guard let start = since else { return nil }
        since = nil
        return .left(to: name, seconds: now - start)
    }
}
