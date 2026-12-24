import Foundation

/// One process in one sample, as the memory guard sees it.
struct GuardProcess: Sendable, Equatable {
    /// A pid is reused once its process is gone: the start time tells the two apart.
    struct Key: Hashable, Sendable {
        var pid: Int32
        var seconds: UInt64
        var microseconds: UInt64
    }

    var pid: Int32
    var ppid: Int32
    var startSeconds: UInt64
    var startMicroseconds: UInt64
    /// The executable's path, empty when the kernel gives none.
    var path: String
    var uid: UInt32
    /// The memory macOS charges to it (phys_footprint, Activity Monitor's "Memory"); nil when it was not read.
    var footprint: UInt64?
    var systemProcess = false
    var scriptAgent = false
    /// memguard itself, as its LaunchAgent starts it.
    var memguard = false
    var startsCommands: Bool

    var key: Key { Key(pid: pid, seconds: startSeconds, microseconds: startMicroseconds) }

    /// The command's name, never its arguments. Claude Code's binary is named after its version.
    var name: String {
        guard let last = path.split(separator: "/").last else { return "?" }
        return path.hasSuffix(MemoryGuard.claudeFolder + last) ? "Claude Code \(last)" : String(last)
    }
}

enum CommandScope: String, Sendable, CaseIterable {
    case agents, anyCommand
}

extension GuardProcess {
    private static let shellNames: Set<Substring> = ["sh", "zsh", "bash", "fish", "tcsh", "csh", "ksh", "dash", "nu", "xonsh", "elvish", "pwsh"]
    private static let registeredShells: Set<String> = {
        guard let list = try? String(contentsOfFile: "/etc/shells", encoding: .utf8) else { return [] }
        return Set(list.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("/") }.map(String.init))
    }()
    private static let terminalExecutables: Set<Substring> = [
        "Terminal", "iTerm2", "kitty", "alacritty", "ghostty", "wezterm-gui", "Warp", "TerminalApp",
    ]

    static func startsCommands(at path: String) -> Bool {
        guard let last = path.split(separator: "/").last else { return false }
        return Self.shellNames.contains(last) || Self.registeredShells.contains(path)
            || (path.contains(".app/Contents/MacOS/") && Self.terminalExecutables.contains(last))
    }

    /// Xcode's command-line toolchain (git, clang, swift-frontend, ld, xcodebuild): commands, though inside Xcode.app.
    /// Only usr/bin, Toolchains and Platforms of the first bundle's Contents/Developer, with no app or XPC inside.
    var isXcodeToolchainCommand: Bool {
        let path = path.lowercased()
        guard let app = path.range(of: ".app/"), path[app.upperBound...].hasPrefix("contents/developer/") else { return false }
        let inside = path[app.upperBound...].dropFirst("contents/developer/".count)
        return ["usr/bin/", "toolchains/", "platforms/"].contains { inside.hasPrefix($0) }
            && !inside.contains(".app/") && !inside.contains(".appex/") && !inside.contains(".xpc/")
    }

    /// A framework build of Python (Homebrew, python.org, the Command Line Tools) always runs from the Python.app inside
    /// its framework: a command, unless another app or bundle holds the framework. Xcode's own python3 is one too.
    var isFrameworkPython: Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let python = Array(parts.suffix(8)), folder = parts.dropLast(8)
        guard python.count == 8, python[0] == "Python.framework" || python[0] == "Python3.framework", python[1] == "Versions",
              python[2].first?.isNumber == true, python[3...] == ["Resources", "Python.app", "Contents", "MacOS", "Python"] else { return false }
        guard let app = folder.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return !folder.contains("Contents") }
        return folder[app].hasPrefix("Xcode") && folder[(app + 1)...] == ["Contents", "Developer", "Library", "Frameworks"]
    }

    var hasProtectedPath: Bool {
        !path.hasPrefix("/") || (path.localizedCaseInsensitiveContains(".app/") && !isXcodeToolchainCommand && !isFrameworkPython)
            || path.localizedCaseInsensitiveContains(".xpc/")
            || path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/lib/")
            || path.hasPrefix("/Library/Apple/") || path.hasPrefix("/usr/sbin/") || path.hasPrefix("/sbin/")
            || path.hasSuffix("/FanMonitor") || path.hasSuffix("/fancurve")
    }
}

/// memguard's rules (~/.claude/skills/memguard/scripts/memguard.py) over process samples: which commands started by
/// an AI agent or a terminal to stop, and which processes to warn about. It only decides; nothing here sends a signal.
struct MemoryGuard: Sendable {
    static let gigabyte: UInt64 = 1 << 30
    static let claudeFolder = "/.local/share/claude/versions/"
    /// Where a `codex` binary is Codex: its own installer, npm, Homebrew (formula and cask), the desktop app.
    static let codexFolders = ["/.codex/packages/", "/node_modules/@openai/codex", "/Cellar/codex/", "/Caskroom/codex/", "/Codex.app/Contents/"]

    /// A process is runaway at `hard`, or at `minimum` once it grew by `growth` within `window` seconds.
    struct Rules: Sendable, Equatable {
        var window = 5.0
        var growth = 6 * MemoryGuard.gigabyte
        var minimum = 20 * MemoryGuard.gigabyte
        var hard = 30 * MemoryGuard.gigabyte
    }

    struct Options: Sendable, Equatable {
        /// Stop runaway commands in the selected scope.
        var stopCommands = false
        /// Warn about every runaway process of the user.
        var warnAll = false
        /// Another guard (memguard) is installed: while it runs it handles the agents' commands, and nothing is said
        /// about them.
        var agentsGuardedElsewhere = false
        var scope = CommandScope.agents
    }

    enum Action: Sendable, Equatable { case stop, warn }

    struct Verdict: Sendable, Equatable {
        var action: Action
        /// Report only: whoever acts on verdicts must not signal the process.
        var dryRun: Bool
        var process: GuardProcess
        var footprint: UInt64
        /// How much it grew within the window.
        var growth: UInt64
        /// Big and still growing fast, as opposed to past the hard limit at any speed.
        var growing: Bool
        /// "git(120) <- zsh(110) <- Claude Code 2.1.334(100)", up to the agent when it is still there.
        var chain: String
        var agentCommand = true
    }

    struct Scan: Sendable, Equatable {
        var agents: [Int32] = []
        /// The processes started by an agent, directly or not.
        var watched: [Int32] = []
        var verdicts: [Verdict] = []
    }

    let uid: UInt32
    /// This app: never judged.
    let ownPid: Int32
    var rules = Rules()
    var options = Options()
    var dryRun = false

    /// Seen under an agent, with the program each was running then: they stay watched once the agent has exited.
    private var tagged: [GuardProcess.Key: String] = [:]
    /// One verdict per process and action: a dying process is not stopped twice.
    private var stopped: Set<GuardProcess.Key> = []
    private var protected: Set<GuardProcess.Key> = []
    /// Not settled whether it may be stopped: when to ask again, and how many times it was asked.
    private var unsettled: [GuardProcess.Key: (again: Double, asked: Int)] = [:]
    private var warned: Set<GuardProcess.Key> = []
    /// Over the rules at the last pass, not warned about yet: a warning takes two passes in a row (as Stats'
    /// notifications do). A stop never waits.
    private var suspected: Set<GuardProcess.Key> = []
    private var history: [GuardProcess.Key: [(time: Double, size: UInt64)]] = [:]

    #if DEBUG
    var cacheSizes: [String: Int] {
        ["tagged": tagged.count, "protected": protected.count, "unsettled": unsettled.count, "stopped": stopped.count,
         "warned": warned.count, "suspected": suspected.count, "history": history.count,
         "samples": history.values.reduce(0) { $0 + $1.count }]
    }
    #endif

    init(uid: UInt32, ownPid: Int32) {
        self.uid = uid
        self.ownPid = ownPid
    }

    /// Claude Code (native install), or the `codex` binary of a Codex install: another program named codex is not one.
    static func isAgentPath(_ path: String) -> Bool {
        // On bytes: String.contains compares characters and costs about 2 µs a path, a thousand paths a second.
        var path = path
        return path.withUTF8 { bytes in
            if has(bytes, claudeFolder) { return true }
            // The binary's name first, which nearly every path fails: "codex", or the cask's "codex-<arch>-apple-darwin".
            let name = bytes[((bytes.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1)...]
            guard name.elementsEqual("codex".utf8) || (name.starts(with: "codex-".utf8) && name.suffix(13).elementsEqual("-apple-darwin".utf8))
            else { return false }
            return codexFolders.contains { has(bytes, $0) }
        }
    }

    private static func has(_ bytes: UnsafeBufferPointer<UInt8>, _ part: String) -> Bool {
        part.utf8.withContiguousStorageIfAvailable { memmem(bytes.baseAddress, bytes.count, $0.baseAddress, $0.count) != nil } ?? false
    }

    /// An agent, unless it runs the very program its parent runs: that is Claude Code's embedded ripgrep, which is
    /// Claude's own binary started again. An agent that another agent started is an agent.
    static func isAgentRoot(path: String, parentPath: String) -> Bool {
        path != parentPath && isAgentPath(path)
    }

    /// The pids with an ancestor in `roots`, the roots themselves left out.
    static func descendants(of roots: Set<Int32>, parents: [Int32: Int32], includingNestedRoots: Bool = false) -> Set<Int32> {
        var under: [Int32: Bool] = [:], chain: [Int32] = []
        under.reserveCapacity(parents.count)
        for pid in parents.keys {
            chain.removeAll(keepingCapacity: true)
            var current = pid, result = false
            while true {
                if let known = under[current] {
                    result = known
                    break
                }
                chain.append(current)
                let parent = parents[current] ?? 0
                if roots.contains(parent) {
                    result = true
                    break
                }
                // No parent of the user's, or a loop of parents.
                if parent <= 1 || parents[parent] == nil || chain.contains(parent) { break }
                current = parent
            }
            for pid in chain { under[pid] = result }
        }
        var found: Set<Int32> = []
        for (pid, isUnder) in under where isUnder && (includingNestedRoots || !roots.contains(pid)) { found.insert(pid) }
        return found
    }

    /// One pass over a sample of the processes; `now` is a monotonic clock in seconds.
    /// Other users' processes only lend their path to tell a helper from an agent.
    /// `footprint` reads the memory of the processes that are judged, and only theirs; without it the sample's own is used.
    mutating func scan(_ processes: [GuardProcess], now: Double, footprint: ((GuardProcess) -> UInt64?)? = nil) -> Scan {
        // Where each pid is in the sample, and the parent of each of the user's own: no copies of the processes.
        var position: [Int32: Int] = [:], parents: [Int32: Int32] = [:], alive: Set<GuardProcess.Key> = []
        position.reserveCapacity(processes.count)
        for (index, process) in processes.enumerated() {
            position[process.pid] = index
            guard process.uid == uid else { continue }
            parents[process.pid] = process.ppid
            alive.insert(process.key)
        }
        for key in tagged.keys.filter({ !alive.contains($0) }) { tagged[key] = nil }
        protected.formIntersection(alive)
        for key in unsettled.keys.filter({ !alive.contains($0) }) { unsettled[key] = nil }
        stopped.formIntersection(alive)
        warned.formIntersection(alive)
        for key in history.keys.filter({ !alive.contains($0) }) { history[key] = nil }

        var agents: Set<Int32> = []
        for process in processes where process.uid == uid {
            let parentPath = position[process.ppid].map { processes[$0].path } ?? ""
            if process.scriptAgent {
                tagged[process.key] = nil
                agents.insert(process.pid)
                continue
            }
            guard Self.isAgentRoot(path: process.path, parentPath: parentPath) else { continue }
            // A helper that lost its parent runs what it ran when it was tagged and stays a command; a command that
            // has since become an agent (a shell that ran `exec codex`) is an agent, and an agent is never stopped.
            if let was = tagged[process.key] {
                if was == process.path { continue }
                tagged[process.key] = nil
            }
            agents.insert(process.pid)
        }
        let taggedPids = Set(tagged.keys.map(\.pid))
        let watched = Self.descendants(of: agents.union(taggedPids), parents: parents).union(taggedPids)
        for pid in watched {
            if let index = position[pid], tagged[processes[index].key] == nil { tagged[processes[index].key] = processes[index].path }
        }
        let commands: Set<Int32>
        if options.stopCommands && options.scope == .anyCommand {
            let shells = Set(processes.lazy.filter { [uid] in $0.uid == uid && $0.startsCommands }.map(\.pid))
            commands = Self.descendants(of: shells, parents: parents, includingNestedRoots: true)
        } else {
            commands = []
        }
        let own: (Int32) -> GuardProcess? = { pid in position[pid].map { processes[$0] }.flatMap { $0.uid == uid ? $0 : nil } }
        // A plist left behind watches nothing: the other guard counts while its process is in the sample.
        let guardedElsewhere = options.agentsGuardedElsewhere && processes.contains { $0.memguard && $0.uid == uid }

        var verdicts: [Verdict] = [], over: Set<GuardProcess.Key> = []
        defer { suspected = over }
        for process in processes where process.uid == uid && process.pid > 1 && process.pid != ownPid {
            var action: Action
            let key = process.key
            let agentCommand = watched.contains(process.pid)
            if agentCommand && guardedElsewhere { continue }
            if options.stopCommands && (agentCommand || commands.contains(process.pid)) && !agents.contains(process.pid) && uid != 0
                && !protected.contains(key) && now >= unsettled[key]?.again ?? now {
                action = .stop
            } else if options.warnAll {
                action = .warn
            } else {
                continue
            }
            // A warning can wait: a process that was small a moment ago is not read again yet, and its last size is
            // still within the window when it is. An agent's command to stop is read at every pass, as memguard does.
            if action == .warn, let last = history[key]?.last, last.size < rules.minimum / 4, now - last.time < rules.window / 2 { continue }
            guard !(action == .stop ? stopped : warned).contains(key), let size = footprint?(process) ?? process.footprint,
                  let growth = observe(key, now: now, size: size) else { continue }
            if action == .stop && (process.systemProcess || process.hasProtectedPath) {
                protected.insert(key)
                guard options.warnAll, !warned.contains(key) else { continue }
                action = .warn
            }
            if action == .warn {
                over.insert(key)
                guard suspected.contains(key) else { continue }
            }
            if action == .stop { stopped.insert(key) } else { warned.insert(key) }
            verdicts.append(Verdict(
                action: action, dryRun: dryRun, process: process, footprint: size, growth: growth,
                growing: size >= rules.minimum && growth >= rules.growth, chain: Self.chain(from: process.pid, in: own), agentCommand: agentCommand))
        }
        return Scan(agents: agents.sorted(), watched: watched.sorted(), verdicts: verdicts)
    }

    /// Live checks identified a protected process. The warning switch still applies to it.
    mutating func protect(_ verdict: Verdict) {
        protected.insert(verdict.process.key)
        stopped.remove(verdict.process.key)
        unsettled[verdict.process.key] = nil
    }

    /// 2 s after the first check without an answer, then 4, 8… and a minute apart at most.
    static func recheckDelay(asked: Int) -> Double { min(60, pow(2, Double(min(max(asked, 1), 6)))) }

    /// The live checks gave no answer: the process is neither stopped nor protected, and is asked about again later.
    /// Until then the warning switch applies to it.
    mutating func postpone(_ verdict: Verdict, now: Double) {
        let key = verdict.process.key, asked = (unsettled[key]?.asked ?? 0) + 1
        unsettled[key] = (now + Self.recheckDelay(asked: asked), asked)
        stopped.remove(key)
    }

    /// The stop was not carried out (the process could not be identified just then): judge it again at the next scan.
    mutating func retry(_ verdict: Verdict) {
        if verdict.action == .stop { stopped.remove(verdict.process.key) }
    }

    /// The growth within the window when the process is runaway, nil otherwise.
    private mutating func observe(_ key: GuardProcess.Key, now: Double, size: UInt64) -> UInt64? {
        var samples = history.removeValue(forKey: key) ?? []
        samples.append((now, size))
        samples.removeFirst(samples.prefix { now - $0.time > rules.window }.count)
        let growth = size - (samples.min { $0.size < $1.size }?.size ?? size)
        history[key] = samples
        return size >= rules.hard || (size >= rules.minimum && growth >= rules.growth) ? growth : nil
    }

    private static func chain(from pid: Int32, in own: (Int32) -> GuardProcess?) -> String {
        var names: [String] = [], seen: Set<Int32> = [], current = pid
        while let process = own(current), !seen.contains(current), names.count < 12 {
            seen.insert(current)
            names.append("\(process.name)(\(current))")
            current = process.ppid
        }
        return names.joined(separator: " <- ")
    }
}
