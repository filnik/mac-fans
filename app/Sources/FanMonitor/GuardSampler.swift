import Foundation

/// The owner's older guard, a user LaunchAgent that applies the same rules to the agents' commands.
enum Memguard {
    static var plist: String { NSHomeDirectory() + "/Library/LaunchAgents/local.memguard.plist" }
    static var installed: Bool { access(plist, F_OK) == 0 }

    /// What the LaunchAgent starts: python3, then memguard.py. nil when it is not installed.
    static func program(plist: String = Memguard.plist) -> [String]? {
        NSDictionary(contentsOfFile: plist)?["ProgramArguments"] as? [String]
    }

    /// Whether `argv` is memguard as its LaunchAgent starts it: the same script and arguments. The interpreter is not
    /// compared, because macOS's python3 starts another binary.
    static func isRun(by argv: [String], program: [String]) -> Bool {
        program.count > 1 && argv.dropFirst().elementsEqual(program.dropFirst())
    }

    /// A plist left behind watches nothing: memguard counts while a process of this user runs what the plist starts.
    static func isRunning(program: @escaping @Sendable () -> [String]? = { Memguard.program() }) -> Bool {
        guard program() != nil else { return false }
        var sampler = GuardSampler(memguard: program)
        return sampler.sample().contains(where: \.memguard)
    }
}

/// Reads the processes for the memory guard, straight from the kernel: no `ps`, no daemon. The kernel shows a user
/// only their own. The executable path is kept per pid and start time until the process runs another program; the
/// memory is read apart, for the few processes the guard judges.
struct GuardSampler {
    private struct Cached {
        var seconds: UInt64
        var microseconds: UInt64
        /// The kernel's short name and the "has run exec" flag: both change when the process runs another program.
        var command: (UInt64, UInt64)
        var hasRunExec: Bool
        var startsCommands: Bool
        var scriptAgent: Bool
        var memguard: Bool
        var path: String
    }

    private var pids = [Int32](repeating: 0, count: 2048)
    private var cache: [Int32: Cached] = [:]
    var cachedCount: Int { cache.count }
    private var passes = 0
    private let listPids: @Sendable (UnsafeMutableRawPointer?, Int32) -> Int32
    private let memguard: @Sendable () -> [String]?

    init(listPids: @escaping @Sendable (UnsafeMutableRawPointer?, Int32) -> Int32 = proc_listallpids,
         memguard: @escaping @Sendable () -> [String]? = { Memguard.program() }) {
        self.listPids = listPids
        self.memguard = memguard
    }

    mutating func sample() -> [GuardProcess] {
        var count = Int(listPids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride)))
        if count >= pids.count {
            pids = [Int32](repeating: 0, count: count + 1024)
            count = Int(listPids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride)))
        }
        guard count > 0 else { return [] }
        var processes: [GuardProcess] = []
        processes.reserveCapacity(count)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        // What memguard's LaunchAgent starts: read once a pass, and only when one of the user's processes is new.
        var program: [String]?, asked = false
        for pid in pids[..<min(count, pids.count)] where pid > 0 {
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            let command = withUnsafeBytes(of: info.pbi_comm) { $0.loadUnaligned(as: (UInt64, UInt64).self) }
            let hasRunExec = info.pbi_flags & UInt32(PROC_FLAG_EXEC) != 0
            let executable: Cached
            if let cached = cache[pid], cached.seconds == info.pbi_start_tvsec, cached.microseconds == info.pbi_start_tvusec,
               cached.command == command, cached.hasRunExec == hasRunExec {
                executable = cached
            } else {
                let path = Self.path(of: pid), mine = info.pbi_uid == getuid()
                let scriptAgent = mine && Self.isScriptAgent(path: path, argv: ProcessArguments.argv(of: pid))
                if mine, !asked { (program, asked) = (memguard(), true) }
                let isMemguard = mine && program.map { Memguard.isRun(by: ProcessArguments.argv(of: pid) ?? [], program: $0) } == true
                executable = Cached(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec, command: command,
                                    hasRunExec: hasRunExec, startsCommands: GuardProcess.startsCommands(at: path), scriptAgent: scriptAgent,
                                    memguard: isMemguard, path: path)
                cache[pid] = executable
            }
            processes.append(GuardProcess(
                pid: pid, ppid: Int32(bitPattern: info.pbi_ppid), startSeconds: info.pbi_start_tvsec,
                startMicroseconds: info.pbi_start_tvusec, path: executable.path, uid: info.pbi_uid,
                systemProcess: info.pbi_flags & UInt32(PROC_FLAG_SYSTEM) != 0, scriptAgent: executable.scriptAgent,
                memguard: executable.memguard, startsCommands: executable.startsCommands))
        }
        // A dead pid's entry does no harm, its start time gives it away: they are swept once a minute.
        passes += 1
        if passes % 60 == 0 {
            let alive = Set(processes.map(\.pid))
            for pid in cache.keys.filter({ !alive.contains($0) }) { cache[pid] = nil }
        }
        return processes
    }

    /// Claude Code can run inside Node. A Codex launcher is protected, but its native child establishes agent ancestry.
    static func isScriptAgent(path: String, argv: @autoclosure () -> [String]?, protectingTarget: Bool = false) -> Bool {
        guard path.hasSuffix("/node") || path.hasSuffix("/bun") else { return false }
        guard let args = argv(), !args.isEmpty else { return protectingTarget }
        var arguments = args.dropFirst()
        while let first = arguments.first, first.hasPrefix("-") {
            arguments = arguments.dropFirst()
            if first == "--" { break }
            if ["-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions", "--env-file"].contains(first) {
                guard arguments.popFirst() != nil else { return protectingTarget }
            } else {
                // An unfamiliar option may consume the next word. An unreadable or ambiguous argv cannot authorize a stop.
                guard first.contains("=") || ["--no-warnings", "--enable-source-maps", "--trace-warnings"].contains(first) else { return protectingTarget }
            }
        }
        guard let script = arguments.first else { return protectingTarget }
        let name = script.split(separator: "/").last
        if script.hasSuffix("/node_modules/@anthropic-ai/claude-code/cli.js") { return true }
        return protectingTarget && (name == "claude" || name == "codex" || script.contains("/@anthropic-ai/claude-code/") || script.contains("/@openai/codex/"))
    }

    static func path(of pid: Int32) -> String {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4 * Int(MAXPATHLEN)) { buffer in
            let length = Int(proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count)))
            return String(decoding: buffer.prefix(max(0, length)), as: UTF8.self)
        }
    }

    /// phys_footprint in bytes; nil when the process is gone or belongs to someone else.
    static func footprint(of pid: Int32) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }
}
