import Foundation
import os

/// One process of the daemon's `procs` reply.
struct ProcessEntry: Decodable, Sendable, Equatable, Identifiable {
    var pid: Int32
    var uid: UInt32
    var name: String
    var path: String?
    var hint: String?
    var watts: Double
    var cpu: Double
    var memory: Double
    /// The `updated` of the reply this entry comes from: Quit refuses a pid whose process started after it.
    var sampled = 0.0

    private enum CodingKeys: String, CodingKey { case pid, uid, name, path, hint, watts, cpu, memory }

    var id: Int32 { pid }
    var isApp: Bool { path?.contains(".app/Contents/MacOS/") == true && bundlePath != nil }
    /// The outermost .app the executable lives in.
    var bundlePath: String? {
        guard let path, let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }
    /// "java (Gradle daemon)" when the daemon tells two processes of the same name apart.
    var label: String { (hint ?? "").isEmpty ? name : "\(name) (\(hint ?? ""))" }
    /// The daemon's hint, or what the app knows about well-known system processes.
    var caption: String {
        if let hint, !hint.isEmpty { return hint }
        return Self.known[name] ?? ""
    }

    private static var known: [String: String] {
        let spotlight = String(localized: "Spotlight indexing")
        return [
            "WindowServer": String(localized: "Draws the screen"), "kernel_task": String(localized: "macOS kernel"), "mds_stores": spotlight,
            "mds": spotlight, "mdworker_shared": spotlight, "swift-frontend": String(localized: "Swift compiler"),
            "backupd": "Time Machine", "bird": "iCloud Drive", "cloudd": "iCloud", "photoanalysisd": String(localized: "Photos analysis"),
            "coreaudiod": String(localized: "Sound", comment: "What coreaudiod does"), "launchd": String(localized: "Starts every process"),
            "XprotectService": String(localized: "Malware scan"),
        ]
    }
}

struct ProcessSnapshot: Decodable, Sendable, Equatable {
    var updated: Double
    var interval: Double
    var totalWatts: Double
    var processes: [ProcessEntry]

    /// Before the daemon's second sample there is nothing to show yet.
    var isMeasuring: Bool { updated == 0 && processes.isEmpty }
}

/// Talks to fancurve over its Unix socket: one command and an optional authentication round trip per connection.
struct DaemonClient: Sendable {
    enum Failure: Error, Equatable {
        /// Nobody is listening on the socket: no connection, nothing sent.
        case unavailable
        /// Connected, but the request (or the response to the challenge) did not get there in time: fancurve carries nothing out.
        case notDelivered
        /// The request got there and no whole reply came within the time: one that comes later is not read, so the outcome is not known.
        case lateReply
        case refused(String)
        case badReply
    }

    var path = ProcessInfo.processInfo.environment["FANCURVE_SOCKET"] ?? "/var/run/fancurve.sock"
    /// For the whole exchange: connecting, the request, the challenge round trip and the final reply. nil: by the request.
    var limit: Duration?

    /// The most a healthy fancurve takes to answer, from PROTOCOL.md and fancurve.c (serve).
    enum Slowest {
        /// From accept, 2 s each: the request (with the response to the challenge), the signature check, the final reply.
        static let stage = 2.0
        /// `procs` gets its reply directly: no challenge and no check.
        static let read = 2 * stage
        static let change = 3 * stage
    }
    /// 1 in the app; a test shrinks fancurve's times, and the limits with them.
    var scale = 1.0
    /// Half a second over fancurve's slowest (4.5 s for `procs`, 6.5 s for a command): a slow fancurve is not cut off, a stuck one is.
    static func limit(for line: String, scale: Double = 1) -> Duration {
        .seconds(((line == "procs" ? Slowest.read : Slowest.change) + 0.5) * scale)
    }

    static func profile(_ source: StatusV2.PowerSource, _ profile: Profile) -> String {
        "profile \(source.rawValue) \(profile.rawValue)"
    }
    static func manual(percent: Int, duration: ManualDuration) -> String { manual(percent: percent, timer: .choice(duration)) }
    static func manual(percent: Int, timer: ManualTimer) -> String {
        "manual \(min(max(percent, 0), 100)) \(timer.seconds)"
    }

    /// The footer's words for a command that failed; the daemon's reasons are English codes (PROTOCOL.md).
    static func notice(for error: any Error, emergencyOn: Double) -> String {
        guard case Failure.refused(let reason) = error else { return String(localized: "fancurve didn’t answer") }
        switch reason {
        case "max-cooling": return String(localized: "Not available while the chip is at \(Format.degrees(emergencyOn)) °C or more.")
        case "permission denied": return String(localized: "This build of Fan Monitor is not authorized to change settings.")
        case "sleep disabled": return LidWords.sleepDisabled
        case "no lid": return String(localized: "This Mac has no lid.")
        case "lid latched": return LidWords.reopen
        case "no fans": return String(localized: "This Mac has no fans")
        case "timeout": return String(localized: "The fan service timed out. Try again.")
        case "cannot save settings": return String(localized: "fancurve could not save its settings.")
        default: return String(localized: "fancurve refused: \(reason)", comment: "The daemon's English code follows")
        }
    }
    static let auto = "auto"
    static let purgePowerHistory = "purge-power-history"
    /// Starts or renews the quiet of a call for `seconds` (30...600).
    static func quiet(seconds: Int) -> String { "quiet \(min(max(seconds, 30), 600))" }
    static let quietOff = "quiet off"
    static let lidOff = "lid-awake off"
    static func lidLease(renew: Bool, external: Bool) -> String {
        "lid-awake \(renew ? "renew" : "ac") 90 \(external ? 1 : 0)"
    }
    static func lidGuard(_ on: Bool) -> String { "lid-guard \(on ? "on" : "off")" }
    enum LidGuardAnswer: String, Sendable { case keep, sleep }
    static func lidGuardAnswer(_ answer: LidGuardAnswer) -> String { "lid-guard-answer \(answer.rawValue)" }
    static let lidGuardDisplayPrefix = "lid-guard-display "
    static func lidGuardDisplay(_ external: Bool) -> String { "\(lidGuardDisplayPrefix)90 \(external ? 1 : 0)" }

    static func lidTrip(_ degrees: Int) -> String { "lid-trip \(degrees)" }
    static func keepAwake(_ on: Bool) -> String { "keep-awake \(on ? "on" : "off")" }
    /// macOS's energy mode for one power source: 0 Automatic, 1 Low Power, 2 High Power.
    static func energyMode(_ source: StatusV2.PowerSource, _ mode: Int) -> String {
        "energy-mode \(source.rawValue) \(min(max(mode, 0), 2))"
    }

    /// Sends a command that changes something; throws unless the daemon answers `ok`.
    func command(_ request: String) async throws {
        let reply = try await send(request)
        if reply == "ok" || (request.hasPrefix("energy-mode ") && reply == "ok pending") { return }
        throw reply.hasPrefix("error") ? Failure.refused(String(reply.dropFirst(5)).trimmingCharacters(in: .whitespaces)) : .badReply
    }

    func processes() async throws -> ProcessSnapshot {
        let reply = try await send("procs")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard var snapshot = try? decoder.decode(ProcessSnapshot.self, from: Data(reply.utf8)) else { throw Failure.badReply }
        for index in snapshot.processes.indices { snapshot.processes[index].sampled = snapshot.updated }
        return snapshot
    }

    func send(_ request: String) async throws -> String {
        let path = path, limit = limit ?? Self.limit(for: request, scale: scale)
        do {
            // A queue of its own, so a thread at once: a Task or a global queue waits while blocked calls hold one per core.
            let reply = try await withCheckedThrowingContinuation { done in
                DispatchQueue(label: "dev.neednerd.fanmonitor.exchange", qos: .userInitiated).async {
                    done.resume(with: Result { try Self.exchange(path: path, line: request, limit: limit) })
                }
            }
            ClientLog.answered()
            return reply
        } catch let failure as Failure where failure == .notDelivered || failure == .lateReply {
            ClientLog.timedOut(request, failure)
            throw failure
        }
    }

    /// Blocking, for `limit` in all and no longer: connecting, each write and each read wait for what is left of it.
    /// Never call it on the main thread; `send` gives it a thread of its own.
    static func exchange(path: String, line: String, limit: Duration? = nil) throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now + (limit ?? Self.limit(for: line))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Never blocked in a read or a write: poll waits instead, for the time that is left.
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw Failure.unavailable }

        func wait(for events: Int32, or failure: Failure) throws {
            while true {
                let left = (deadline - clock.now).components
                guard left.seconds > 0 || left.attoseconds > 0 else { throw failure }
                var item = pollfd(fd: fd, events: Int16(events), revents: 0)
                let found = poll(&item, 1, Int32(clamping: left.seconds * 1000 + left.attoseconds / 1_000_000_000_000_000 + 1))
                if found > 0 { return }
                if found < 0, errno != EINTR { throw failure }
            }
        }

        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if connected != 0 {
            // A local socket connects at once or not at all; one still on its way gets the time that is left.
            guard errno == EINPROGRESS else { throw Failure.unavailable }
            try wait(for: POLLOUT, or: .notDelivered)
            var failed: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &failed, &size) == 0, failed == 0 else { throw Failure.unavailable }
        }

        func writeLine(_ value: String) throws {
            let bytes = Array((value + "\n").utf8)
            var sent = 0
            while sent < bytes.count {
                try wait(for: POLLOUT, or: .notDelivered)
                let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { throw Failure.notDelivered }
                sent += count
            }
        }
        func readLine() throws -> String {
            var reply = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while reply.count < 1_048_576 {
                try wait(for: POLLIN, or: .lateReply)
                let count = read(fd, &buffer, min(buffer.count, 1_048_576 - reply.count))
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { throw Failure.badReply }
                let part = buffer[..<count]
                if let end = part.firstIndex(of: 10) {
                    guard end == count - 1 else { throw Failure.badReply }
                    reply.append(contentsOf: part[..<end])
                    guard !reply.isEmpty else { throw Failure.badReply }
                    // Refused once past the limit even if it was already buffered (a late thread): one meaning for late, no extra wait.
                    guard clock.now < deadline else { throw Failure.lateReply }
                    return String(decoding: reply, as: UTF8.self)
                }
                reply.append(contentsOf: part)
            }
            throw Failure.badReply
        }

        try writeLine(line)
        let first = try readLine()
        guard first.hasPrefix("challenge ") else { return first }
        let nonce = first.dropFirst("challenge ".count)
        guard line != "procs", nonce.utf8.count == 16,
              nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw Failure.badReply }
        // Without the response fancurve carries nothing out: one that does not get there is a request not delivered.
        try writeLine("response \(nonce)")
        return try readLine()
    }
}

/// fancurve's commands that timed out, in the unified log: the first of each command and kind, then a count every ten
/// minutes, and the totals at the next reply. The command goes out as its first word, from the app's own fixed set.
enum ClientLog {
    struct Timeout: Hashable, Sendable {
        var verb: String
        var late: Bool
    }

    private static let run = OSAllocatedUnfairLock(initialState: FailureRun<Timeout>(every: 600))

    static func verb(_ request: String) -> String {
        let word = request.prefix { $0 != " " && $0 != "\n" }
        return word.count <= 16 && word.allSatisfy({ $0.isASCII && ($0.isLowercase || $0 == "-") }) ? String(word) : "other"
    }

    static func kind(_ late: Bool) -> String { late ? "late reply: the outcome is not known" : "not delivered: nothing was done" }

    static func timedOut(_ request: String, _ failure: DaemonClient.Failure, now: Double = ProcessInfo.processInfo.systemUptime) {
        let timeout = Timeout(verb: verb(request), late: failure == .lateReply)
        switch run.withLock({ $0.failed(timeout, now: now) }) {
        case .first:
            AppLog.daemon.error("\(timeout.verb, privacy: .public): \(kind(timeout.late), privacy: .public)")
        case .reminder(let count, let seconds):
            AppLog.daemon.error("fancurve still not answering: \(count, privacy: .public) more timeouts in \(Int(seconds / 60), privacy: .public) min, the last \(timeout.verb, privacy: .public): \(kind(timeout.late), privacy: .public)")
        case .quiet: break
        }
    }

    /// A command that failed for another reason than a timeout: its first word and why.
    struct CommandFailure: Hashable, Sendable {
        var verb: String
        var why: String
    }

    private static let failures = OSAllocatedUnfairLock(initialState: FailureRun<CommandFailure>(every: 600))

    /// nil for a timeout, which `send` logs already.
    static func failure(_ request: String, _ error: any Error) -> CommandFailure? {
        let why: String
        switch error as? DaemonClient.Failure {
        case .notDelivered?, .lateReply?: return nil
        case .refused(let reason)?: why = "refused (\(code(reason)))"
        case .badReply?: why = "a reply that could not be read"
        case .unavailable?: why = "nobody listening on the socket"
        case nil: why = "error \(LogCode(error))"
        }
        return CommandFailure(verb: verb(request), why: why)
    }

    /// Refused, unreadable or nobody listening: the first of each command and reason, then a count every ten minutes
    /// (a dead service during a call would otherwise say it at every renewal), and the totals at the next command that
    /// goes through. Returns what it said.
    @discardableResult
    static func failed(_ request: String, _ error: any Error, now: Double = ProcessInfo.processInfo.systemUptime) -> FailureRun<CommandFailure>.Say? {
        guard let failure = failure(request, error) else { return nil }
        let say = failures.withLock { $0.failed(failure, now: now) }
        switch say {
        case .first:
            AppLog.daemon.error("\(failure.verb, privacy: .public) failed: \(failure.why, privacy: .public)")
        case .reminder(let count, let seconds):
            AppLog.daemon.error("commands still failing: \(count, privacy: .public) more in \(Int(seconds / 60), privacy: .public) min, the last \(failure.verb, privacy: .public): \(failure.why, privacy: .public)")
        case .quiet: break
        }
        return say
    }

    private static let drops = OSAllocatedUnfairLock(initialState: FailureRun<String>(every: 600))

    /// The line for a command the full queue dropped (the oldest, `limit` waiting): the first of a run, then a count every
    /// ten minutes; nil in between.
    static func droppedLine(_ say: FailureRun<String>.Say, verb: String, limit: Int) -> String? {
        switch say {
        case .first: "command queue full (\(limit) waiting, fancurve slow or gone): dropped the oldest, a \(verb)"
        case .reminder(let count, let seconds): "command queue still full: \(count) more dropped in \(Int(seconds / 60)) min, the last a \(verb)"
        case .quiet: nil
        }
    }

    static func dropped(_ request: String, limit: Int, now: Double = ProcessInfo.processInfo.systemUptime) {
        let say = drops.withLock { $0.failed("queue", now: now) }
        if let line = droppedLine(say, verb: verb(request), limit: limit) { AppLog.daemon.error("\(line, privacy: .public)") }
    }

    /// A command went through: ends a run of failed ones with its totals.
    static func commandWent(now: Double = ProcessInfo.processInfo.systemUptime) {
        if let summary = drops.withLock({ $0.succeeded(now: now) }) {
            AppLog.daemon.notice("fancurve takes commands again after \(summary.total, privacy: .public) dropped from a full queue in \(Int(summary.seconds), privacy: .public) s")
        }
        guard let summary = failures.withLock({ $0.succeeded(now: now) }) else { return }
        AppLog.daemon.notice("commands go through again after \(summary.total, privacy: .public) failures in \(Int(summary.seconds), privacy: .public) s")
    }

    /// fancurve refuses with short English codes (PROTOCOL.md); anything else is not logged as it came.
    static func code(_ reason: String) -> String {
        reason.count <= 40 && reason.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || " -_".contains($0)) }) ? reason : "other"
    }

    static func answered(now: Double = ProcessInfo.processInfo.systemUptime) {
        guard let summary = run.withLock({ $0.succeeded(now: now) }) else { return }
        let late = summary.kinds.filter(\.key.late).values.reduce(0, +)
        AppLog.daemon.notice("fancurve answers again after \(summary.total, privacy: .public) timeouts in \(Int(summary.seconds), privacy: .public) s (\(late, privacy: .public) of them late replies)")
    }
}
