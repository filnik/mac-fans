import Foundation
import Observation

/// "Runaway processes" in Settings: both switches are off until the user turns them on.
struct GuardSettings: Sendable, Equatable {
    enum Toggle: Sendable { case stopCommands, warnAll }

    static let stopKey = "guardStopAgents", warnKey = "guardWarnAll"

    static let scopeKey = "guardCommandScope"
    var stopCommands = false
    var warnAll = false
    /// memguard is running: it already stops the agents' commands, so Fan Monitor leaves them to it.
    var memguard = false
    var scope = CommandScope.agents
    var delegated: Bool { memguard && scope == .agents }

    /// What was chosen, with memguard in the way of the first switch.
    static func resolved(stopCommands: Bool, warnAll: Bool, memguard: Bool, scope: CommandScope = .agents) -> GuardSettings {
        GuardSettings(stopCommands: stopCommands && (!memguard || scope == .anyCommand), warnAll: warnAll, memguard: memguard, scope: scope)
    }
}

/// The only code of the guard that sends a signal.
enum GuardStop {
    enum Outcome: Equatable {
        /// SIGKILL sent; the command line as it was read while the process was frozen.
        case stopped(command: [String])
        case skipped
        case protected
        /// Whether it may be stopped is not settled yet: nothing lasting was done, ask again later.
        case inconclusive
        case failed(errno: Int32)
    }

    /// Who has the pid, against the process of the verdict (same uid and start time).
    private enum Holder: Equatable {
        case same
        /// Another process: the pid changed hands.
        case other(ProcessIdentity)
        /// No process has the pid.
        case gone
        /// A process has the pid and the kernel does not say which.
        case unreadable
    }

    /// Freezes the process, reads its command line and kills it, as memguard does. Nothing is sent for a dry run, a
    /// warning, another user's process, this app, or a pid that is no longer the process of the verdict.
    /// The pid is checked before the freeze, after it and right before the kill. macOS has no way to signal "this pid
    /// only if it is still that process" by pid: what is left is the instant between the last check and the kill,
    /// in which the frozen process would have to be killed by someone else, reaped, and its pid handed out again.
    /// `clock` is the wall clock a process start time is read from; signal 0 only asks whether the pid has a process.
    static func perform(
        _ verdict: MemoryGuard.Verdict, me: UInt32 = getuid(), ownPid: Int32 = getpid(),
        clock: () -> Double = { Date().timeIntervalSince1970 }, lookup: ProcessIdentity.Lookup = ProcessIdentity.current,
        eligible: (GuardProcess) -> GuardProtection.Answer = { GuardProtection.check($0) },
        command: (Int32) -> [String]? = ProcessDetails.argv(of:), signal: (Int32, Int32) -> Int32 = { kill($0, $1) }
    ) -> Outcome {
        let process = verdict.process
        func holder() -> Holder {
            // Asked twice: a read that failed once, with a process there, gets a second chance.
            for attempt in 0..<2 {
                if let now = lookup(process.pid) {
                    let same = now.uid == process.uid && now.startSeconds == Int64(bitPattern: process.startSeconds)
                        && now.startMicroseconds == Int64(bitPattern: process.startMicroseconds)
                    return same ? .same : .other(now)
                }
                if attempt == 0, signal(process.pid, 0) != 0, errno == ESRCH { return .gone }
            }
            return .unreadable
        }
        guard verdict.action == .stop, !verdict.dryRun, ProcessQuit.canQuit(uid: process.uid, pid: process.pid, me: me, myPid: ownPid) else { return .skipped }
        guard process.uid != 0, !process.hasProtectedPath else { return .protected }
        switch eligible(process) {
        case .stoppable: break
        case .protected: return .protected
        case .inconclusive: return .inconclusive
        }
        guard holder() == .same else { return .skipped }
        guard signal(process.pid, SIGSTOP) == 0 else { return errno == ESRCH ? .skipped : .failed(errno: errno) }
        let frozenAt = clock()
        /// Undoes the SIGSTOP for the process that got it, and for no other.
        func release(_ holder: Holder) {
            switch holder {
            case .same: _ = signal(process.pid, SIGCONT)
            // It took the pid between the first check and the SIGSTOP: it is the one frozen.
            case .other(let now) where now.started <= frozenAt: _ = signal(process.pid, SIGCONT)
            // It started after the SIGSTOP and never got it; it may be stopped by its owner: nothing is sent.
            case .other, .gone: break
            // The choice: a process is there, the SIGSTOP went to this pid and nothing says it changed hands. A command
            // left frozen for good is the worse mistake, so it runs on and is judged again at the next pass.
            case .unreadable: _ = signal(process.pid, SIGCONT)
            }
        }
        let frozen = holder()
        guard frozen == .same else {
            release(frozen)
            return .skipped
        }
        let argv = command(process.pid) ?? []
        // Both checked again, the identity last, right before the kill.
        let answer = eligible(process), last = holder()
        guard last == .same, answer == .stoppable else {
            release(last)
            return last != .same ? .skipped : answer == .protected ? .protected : .inconclusive
        }
        // A process that cannot be killed stays frozen, as with memguard: it no longer grows.
        return signal(process.pid, SIGKILL) == 0 ? .stopped(command: argv) : .failed(errno: errno)
    }
}

/// ~/Library/Logs/FanMonitor/guard.log: one line for each process stopped, as memguard's KILLED lines. Past 5 MB it
/// becomes guard.log.old, in place of the one before, and a new file starts.
enum GuardLog {
    static var path: String { NSHomeDirectory() + "/Library/Logs/FanMonitor/guard.log" }

    /// "2026-12-05 14:20:07 KILLED pid=120 31.2 GB (+7.1 GB) | git grep -E x | git(120) <- zsh(110) <- Claude Code 2.1.334(100)"
    static func killed(_ verdict: MemoryGuard.Verdict, command: [String], at date: Date, timeZone: TimeZone = .current) -> String {
        let line = command.isEmpty ? verdict.process.path : command.joined(separator: " ")
        return "\(stamp(date, timeZone)) KILLED pid=\(verdict.process.pid) \(Format.memory(bytes: Double(verdict.footprint), Format.english)) "
            + "(+\(Format.memory(bytes: Double(verdict.growth), Format.english))) | \(oneLine(line)) | \(verdict.chain)"
    }

    static func failed(_ verdict: MemoryGuard.Verdict, errno code: Int32, at date: Date, timeZone: TimeZone = .current) -> String {
        "\(stamp(date, timeZone)) cannot stop pid=\(verdict.process.pid) \(verdict.process.name): \(String(cString: strerror(code)))"
    }

    static let cap: off_t = 5 << 20

    static func append(_ line: String, to path: String = GuardLog.path, cap: off_t = GuardLog.cap, setMode: (Int32, mode_t) -> Int32 = fchmod) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard var file = openPrivate(path, setMode) else { return }
        var info = stat()
        if fstat(file, &info) == 0, info.st_size >= cap {
            // The file that moves is private already, and rename() replaces a link left at guard.log.old, never follows it.
            if rename(path, path + ".old") == 0 {
                close(file)
                guard let fresh = openPrivate(path, setMode) else { return }
                file = fresh
            } else {
                // It cannot move, e.g. a folder is in the way: emptied, so the cap holds all the same.
                ftruncate(file, 0)
            }
        }
        defer { close(file) }
        _ = (line + "\n").withCString { write(file, $0, strlen($0)) }
    }

    private static func openPrivate(_ path: String, _ setMode: (Int32, mode_t) -> Int32) -> Int32? {
        let file = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard file >= 0 else { return nil }
        // The mode of open() only counts for a new file: one that was already there may be readable by others.
        guard setMode(file, 0o600) == 0 else {
            close(file)
            return nil
        }
        return file
    }

    private static func stamp(_ date: Date, _ timeZone: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateTimeSeparator(.space).time(includingFractionalSeconds: false))
    }

    /// The whole command, however long: its end often says what it was doing.
    private static func oneLine(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }
}

/// What the notification says: the command's name and its memory, never its arguments, which can hold private paths.
enum GuardNotice {
    static func text(_ verdict: MemoryGuard.Verdict, name: String, window: Double = MemoryGuard.Rules().window) -> (title: String, body: String) {
        let size = Format.memory(bytes: Double(verdict.footprint)), growth = Format.memory(bytes: Double(verdict.growth))
        let seconds = Format.whole(window)
        switch verdict.action {
        case .stop:
            if !verdict.agentCommand {
                let body = verdict.growing
                    ? String(localized: "Its memory reached \(size), up by \(growth) in \(seconds) seconds.")
                    : String(localized: "Its memory reached \(size).")
                return (String(localized: "Stopped \(name)"), body)
            }
            return (
                String(localized: "Stopped \(name)", comment: "Notification title: the command the memory guard stopped"),
                verdict.growing
                    ? String(localized: "An AI agent started it and its memory reached \(size), \(growth) more than \(seconds) seconds earlier.")
                    : String(localized: "An AI agent started it and its memory reached \(size)."))
        case .warn:
            let rest = String(localized: "Fan Monitor didn’t stop it: you can quit it in the Processes tab.")
            return (
                String(localized: "\(name) is using \(size) of memory"),
                verdict.growing ? String(localized: "It grew by \(growth) in \(seconds) seconds.") + " " + rest : rest)
        }
    }

    /// The name the command was called by ("rg" for Claude Code's embedded ripgrep), or the executable's.
    static func name(_ verdict: MemoryGuard.Verdict, command: [String]) -> String {
        command.first?.split(separator: "/").last.map(String.init) ?? verdict.process.name
    }

    static func post(_ verdict: MemoryGuard.Verdict, command: [String] = []) {
        let notice = text(verdict, name: name(verdict, command: command))
        MaxCoolingNotice.post(title: notice.title, body: notice.body)
    }
}

/// Runs the guard once a second while a switch is on, and not at all otherwise. Off the main thread, which may be
/// stuck when memory runs out.
actor GuardWorker {
    private var engine = MemoryGuard(uid: getuid(), ownPid: getpid())
    private var sampler: GuardSampler
    private let makeSampler: @Sendable () -> GuardSampler

    init(makeSampler: @escaping @Sendable () -> GuardSampler = { GuardSampler() }) {
        self.makeSampler = makeSampler
        sampler = makeSampler()
    }
    private var settings = GuardSettings()
    private var revision = 0
    private var loop: Task<Void, Never>?
    deinit { loop?.cancel() }

    /// `revision` grows with every change: one that arrives late is dropped.
    func apply(_ settings: GuardSettings, revision: Int) {
        guard revision > self.revision else { return }
        self.revision = revision
        self.settings = settings
        let on = settings.stopCommands || settings.warnAll
        if on, loop == nil {
            loop = Task(priority: .userInitiated) { [weak self] in
                let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for runaway processes")
                defer { ProcessInfo.processInfo.endActivity(awake) }
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    let started = clock.now
                    await self?.pass()
                    let rest = max(.seconds(1) - (clock.now - started), .milliseconds(50))
                    do { try await Task.sleep(for: rest, tolerance: .milliseconds(100)) } catch { return }
                }
            }
        } else if !on, let running = loop {
            running.cancel()
            loop = nil
            engine = MemoryGuard(uid: getuid(), ownPid: getpid())
            sampler = makeSampler()
        }
    }

    private func pass() {
        guard !Task.isCancelled else { return }
        // memguard may be installed while the switch is on: from then on, while it runs, the agents' commands are its own.
        let memguard = Memguard.installed
        engine.options = MemoryGuard.Options(
            stopCommands: settings.stopCommands, warnAll: settings.warnAll, agentsGuardedElsewhere: memguard, scope: settings.scope)
        let scan = engine.scan(sampler.sample(), now: ProcessInfo.processInfo.systemUptime) { GuardSampler.footprint(of: $0.pid) }
        for verdict in scan.verdicts {
            switch verdict.action {
            case .warn: GuardNotice.post(verdict)
            case .stop:
                let outcome = GuardStop.perform(verdict, eligible: { process in
                    verdict.agentCommand && Memguard.isRunning() ? .protected : GuardProtection.check(process)
                })
                switch outcome {
                case .stopped(let command):
                    GuardLog.append(GuardLog.killed(verdict, command: command, at: .now))
                    GuardNotice.post(verdict, command: command)
                case .failed(let code): GuardLog.append(GuardLog.failed(verdict, errno: code, at: .now))
                case .skipped: engine.retry(verdict)
                case .protected: engine.protect(verdict)
                case .inconclusive: engine.postpone(verdict, now: ProcessInfo.processInfo.systemUptime)
                }
            }
        }
    }
}

/// The switches as Settings shows them, kept in the user defaults, and the worker that follows them.
@MainActor
@Observable
final class GuardController {
    private(set) var settings = GuardSettings()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let worker: GuardWorker
    @ObservationIgnored private var revision = 0
    /// Whether memguard ran at the last check. Reading it samples every process of the user (about 24 ms), so it
    /// happens off the main thread, at launch and when the panel opens; the switches reuse the last answer.
    @ObservationIgnored private var memguardRunning = false
    @ObservationIgnored private var memguardCheck: Task<Void, Never>?
    @ObservationIgnored private let memguardProbe: @Sendable () -> Bool

    init(defaults: UserDefaults = .standard, worker: GuardWorker = GuardWorker(),
         memguardProbe: @escaping @Sendable () -> Bool = { Memguard.isRunning() }) {
        self.worker = worker
        self.defaults = defaults
        self.memguardProbe = memguardProbe
    }

    /// At launch and when the panel opens: memguard may have been started or stopped meanwhile. The check runs off the
    /// main thread; the settings follow when it answers.
    @ObservationIgnored private var memguardSeen = LogChanges<Bool>()

    @discardableResult
    func refresh() -> Task<Void, Never> {
        memguardCheck?.cancel()
        let probe = memguardProbe
        let check = Task { [weak self] in
            let running = await Task.detached { probe() }.value
            guard !Task.isCancelled, let self else { return }
            if self.memguardSeen.changed(running) {
                AppLog.memguard.notice("memguard \(running ? "running: it watches AI-agent commands, so Stop runaway commands stays off unless Commands to stop is Any command" : "not running", privacy: .public)")
            }
            self.memguardRunning = running
            self.resolve()
        }
        memguardCheck = check
        return check
    }

    /// With memguard running the first switch goes off and stays off: stopping memguard does not turn it back on.
    private func resolve() {
        let next = GuardSettings.resolved(
            stopCommands: defaults.bool(forKey: GuardSettings.stopKey), warnAll: defaults.bool(forKey: GuardSettings.warnKey),
            memguard: memguardRunning, scope: defaults.string(forKey: GuardSettings.scopeKey).flatMap(CommandScope.init) ?? .agents)
        if next.delegated, defaults.bool(forKey: GuardSettings.stopKey) { defaults.set(false, forKey: GuardSettings.stopKey) }
        guard next != settings else { return }
        settings = next
        revision += 1
        Task { [worker, revision] in await worker.apply(next, revision: revision) }
    }

    func setScope(_ scope: CommandScope) {
        defaults.set(scope.rawValue, forKey: GuardSettings.scopeKey)
        resolve()
    }

    func set(_ toggle: GuardSettings.Toggle, _ on: Bool) {
        defaults.set(on, forKey: toggle == .stopCommands ? GuardSettings.stopKey : GuardSettings.warnKey)
        resolve()
    }
}
