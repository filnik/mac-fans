import CoreGraphics
import Foundation
import os
import Testing
@testable import FanMonitor

private let me: UInt32 = 501
private let app: Int32 = 999
private let claude = "/Users/me/.local/share/claude/versions/2.1.334"
private let codex = "/Users/me/.codex/packages/standalone/0.174.0-aarch64-apple-darwin/bin/codex"

private func process(
    _ pid: Int32, parent: Int32, _ path: String, gb: Double = 0.1, start: UInt64 = 1, uid: UInt32 = me
) -> GuardProcess {
    GuardProcess(
        pid: pid, ppid: parent, startSeconds: start, startMicroseconds: 0, path: path, uid: uid,
        footprint: UInt64(gb * Double(MemoryGuard.gigabyte)), startsCommands: GuardProcess.startsCommands(at: path))
}

/// memguard's own process. The other guard takes the agents' commands only while it runs (6 Dec, G04): its plist
/// alone, `agentsGuardedElsewhere`, used to be enough.
private let memguardProcess: GuardProcess = {
    var running = process(900, parent: 1, "/usr/bin/python3")
    running.memguard = true
    return running
}()

private func engine(stop: Bool = true, warn: Bool = false) -> MemoryGuard {
    var engine = MemoryGuard(uid: me, ownPid: app)
    engine.options = MemoryGuard.Options(stopCommands: stop, warnAll: warn)
    return engine
}

/// Claude Code (100), its shell (110) and a command (120) at `gb`.
private func session(_ gb: Double) -> [GuardProcess] {
    [process(100, parent: 1, claude), process(110, parent: 100, "/bin/zsh"), process(120, parent: 110, "/usr/bin/git", gb: gb)]
}

/// The command at each size in turn, `step` seconds apart: the pids stopped at each pass.
private func stopped(_ sizes: [Double], step: Double = 1, in engine: inout MemoryGuard) -> [[Int32]] {
    sizes.enumerated().map { index, gb in
        engine.scan(session(gb), now: Double(index) * step).verdicts.filter { $0.action == .stop }.map(\.process.pid)
    }
}

struct MemoryGuardTests {
    @Test func `a command at 30 GB is stopped at any speed and one just below is not`() {
        var slow = engine()
        #expect(stopped([29.9, 29.9, 29.9], in: &slow) == [[], [], []])
        var hard = engine()
        let verdict = hard.scan(session(30), now: 0).verdicts.first
        #expect(verdict?.action == .stop && verdict?.process.pid == 120 && verdict?.growing == false && verdict?.dryRun == false)
        #expect(verdict?.chain == "git(120) <- zsh(110) <- Claude Code 2.1.334(100)")
    }

    @Test func `a command at 20 GB that grew 6 GB is stopped and one that grew less or stayed below is not`() {
        var fast = engine()
        #expect(stopped([14, 20], in: &fast) == [[], [120]])
        var slower = engine()
        #expect(stopped([14.1, 20, 20], in: &slower) == [[], [], []])
        var below = engine()
        #expect(stopped([13, 19.9], in: &below) == [[], []])
        var growth = engine()
        _ = growth.scan(session(15), now: 0)
        let verdict = growth.scan(session(22), now: 1).verdicts.first
        #expect(verdict?.growth == 7 * MemoryGuard.gigabyte && verdict?.footprint == 22 * MemoryGuard.gigabyte && verdict?.growing == true)
    }

    @Test func `growth counts within the last 5 seconds and not before`() {
        var inside = engine()
        #expect(stopped([15, 21], step: 5, in: &inside) == [[], [120]])
        var outside = engine()
        #expect(stopped([15, 21], step: 5.5, in: &outside) == [[], []])
        // 1 GB a second: never 6 GB within the window, until the hard limit.
        var leak = engine()
        #expect(stopped((15...30).map(Double.init), in: &leak) == Array(repeating: [], count: 15) + [[120]])
    }

    @Test func `a Gradle style burst that stays under 20 GB is not stopped`() {
        var gradle = engine()
        #expect(stopped([1, 9, 17, 19.9, 19.9, 12], in: &gradle) == Array(repeating: [], count: 6))
    }

    @Test func `a command stays watched after its agent and its shell exit`() {
        var guardian = engine()
        #expect(guardian.scan(session(1), now: 0).watched == [110, 120])
        let orphan = [process(120, parent: 1, "/usr/bin/git", gb: 31)]
        let scan = guardian.scan(orphan, now: 1)
        #expect(scan.agents.isEmpty && scan.watched == [120])
        #expect(scan.verdicts.map(\.action) == [.stop] && scan.verdicts.first?.chain == "git(120)")
        // Stopped once: a process that is slow to die gets no second verdict.
        #expect(guardian.scan(orphan, now: 2).verdicts.isEmpty)
    }

    @Test func `a process no agent started is never stopped and is warned about only when asked`() {
        let mine = [
            process(50, parent: 1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
            process(60, parent: 50, "/bin/zsh"), process(70, parent: 60, "/usr/bin/git", gb: 40),
        ]
        var stopOnly = engine()
        let scan = stopOnly.scan(mine, now: 0)
        #expect(scan.agents.isEmpty && scan.watched.isEmpty && scan.verdicts.isEmpty)
        var both = engine(warn: true)
        // A warning takes two passes in a row over the rules.
        #expect(both.scan(mine + session(1), now: 0).verdicts.isEmpty)
        let warned = both.scan(mine + session(1), now: 1).verdicts
        #expect(warned.map(\.action) == [.warn] && warned.first?.process.pid == 70)
        #expect(both.scan(mine + session(1), now: 2).verdicts.isEmpty)
    }

    @Test func `a warning waits for a second pass over the rules and starts again after a pass under them`() {
        func sample(_ gb: Double) -> [GuardProcess] { [process(70, parent: 1, "/usr/bin/python3", gb: gb)] }
        var guardian = engine(stop: false, warn: true)
        let sizes: [Double] = [40, 12, 40, 40, 40]
        let verdicts = sizes.enumerated().map { guardian.scan(sample($1), now: Double($0)).verdicts.map(\.action) }
        #expect(verdicts == [[], [], [], [.warn], []])
        // An agent's command is stopped at the first pass: stopping never waits.
        var stopping = engine()
        #expect(stopping.scan(session(40), now: 0).verdicts.map(\.action) == [.stop])
    }

    @Test func `warnings alone never stop an agent command and leave it to another guard that has it`() {
        var warnOnly = engine(stop: false, warn: true)
        #expect(warnOnly.scan(session(40), now: 0).verdicts.isEmpty)
        #expect(warnOnly.scan(session(40), now: 1).verdicts.map(\.action) == [.warn])
        var elsewhere = engine(stop: false, warn: true)
        elsewhere.options.agentsGuardedElsewhere = true
        let other = process(70, parent: 1, "/usr/bin/python3", gb: 40)
        #expect(elsewhere.scan(session(40) + [other, memguardProcess], now: 0).verdicts.isEmpty)
        #expect(elsewhere.scan(session(40) + [other, memguardProcess], now: 1).verdicts.map(\.process.pid) == [70])
        var off = engine(stop: false)
        #expect(off.scan(session(40) + [other], now: 0).verdicts.isEmpty)
    }

    @Test func `a pid reused by another process is neither watched nor judged on the old sizes`() {
        var guardian = engine()
        _ = guardian.scan(session(15), now: 0)
        let stranger = process(120, parent: 1, "/usr/bin/python3", gb: 40, start: 2)
        let scan = guardian.scan([stranger], now: 1)
        #expect(scan.watched.isEmpty && scan.verdicts.isEmpty)
        // A new command of the agent on the same pid starts from its own first size.
        var again = engine()
        _ = again.scan(session(14), now: 0)
        let reused = Array(session(0.1).prefix(2)) + [process(120, parent: 110, "/usr/bin/git", gb: 21, start: 2)]
        #expect(again.scan(reused, now: 1).verdicts.isEmpty)
        #expect(again.scan(reused, now: 2).watched == [110, 120])
    }

    @Test func `the app itself and other users and launchd are never judged`() {
        var guardian = engine(warn: true)
        let processes = [
            process(100, parent: 1, claude), process(app, parent: 100, "/Applications/Fan Monitor.app/Contents/MacOS/FanMonitor", gb: 40),
            process(130, parent: 100, "/usr/bin/sudo", gb: 40, uid: 0), process(131, parent: 130, "/usr/bin/git", gb: 40, uid: 0),
            process(132, parent: 100, "/usr/bin/git", gb: 40, uid: 502), process(1, parent: 0, "/sbin/launchd", gb: 40),
            process(140, parent: app, "/usr/bin/git", gb: 31),
        ]
        let scan = guardian.scan(processes, now: 0)
        // The app's own children are still an agent's commands when an agent started the app.
        #expect(scan.verdicts.map(\.process.pid) == [140] && scan.verdicts.first?.action == .stop)
        #expect(scan.watched == [140, app])
    }

    @Test func `Claude Code running its own binary is a watched helper and an agent started by a command stays an agent`() {
        var guardian = engine()
        let processes = session(1) + [
            process(140, parent: 100, claude, gb: 31), process(150, parent: 110, codex, gb: 40),
            process(151, parent: 150, "/usr/bin/git", gb: 31),
        ]
        for pass in 0..<2 {
            let scan = guardian.scan(processes, now: Double(pass))
            #expect(scan.agents == [100, 150] && scan.watched == [110, 120, 140, 151])
            #expect(scan.verdicts.map(\.process.pid) == (pass == 0 ? [140, 151] : []))
        }
        #expect(MemoryGuard.isAgentPath(codex) && MemoryGuard.isAgentPath(claude))
        #expect(!MemoryGuard.isAgentPath("/usr/local/bin/codex-helper") && !MemoryGuard.isAgentPath("/usr/local/bin/claude") && !MemoryGuard.isAgentPath(""))
    }

    @Test func `an agent started directly by another agent is an agent and is never stopped`() {
        var guardian = engine()
        let processes = [process(10, parent: 1, claude), process(11, parent: 10, codex, gb: 40), process(12, parent: 11, "/usr/bin/git", gb: 31)]
        let scan = guardian.scan(processes, now: 0)
        #expect(scan.agents == [10, 11] && scan.watched == [12] && scan.verdicts.map(\.process.pid) == [12])
    }

    @Test func `a watched shell that becomes an agent is no longer a command and a helper that lost its parent still is`() {
        var guardian = engine()
        let before = [process(10, parent: 1, claude), process(12, parent: 10, "/bin/zsh"), process(13, parent: 10, claude)]
        #expect(guardian.scan(before, now: 0).watched == [12, 13])
        let after = [
            process(12, parent: 1, codex, gb: 40), process(13, parent: 1, claude, gb: 31), process(14, parent: 12, "/usr/bin/git", gb: 31),
        ]
        for pass in 1...2 {
            let scan = guardian.scan(after, now: Double(pass))
            #expect(scan.agents == [12] && scan.watched == [13, 14])
            #expect(scan.verdicts.map(\.process.pid) == (pass == 1 ? [13, 14] : []))
        }
    }

    @Test func `Codex is a binary inside a Codex install and not anything named codex`() {
        let installs = [
            codex, "/Users/me/.codex/packages/app-server-daemon/releases/0.174.0-aarch64-apple-darwin/bin/codex",
            "/opt/homebrew/Cellar/codex/0.174.0/bin/codex", "/opt/homebrew/Caskroom/codex/0.174.0/codex-aarch64-apple-darwin",
            "/opt/homebrew/lib/node_modules/@openai/codex/vendor/aarch64-apple-darwin/codex/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
        ]
        for path in installs { #expect(MemoryGuard.isAgentPath(path), "\(path)") }
        let others = [
            "codex", "/usr/local/bin/codex", "/Users/me/bin/codex", "/Applications/Codex Editor.app/Contents/MacOS/codex",
            "/Users/me/.codex/packages/standalone/0.174.0-aarch64-apple-darwin/bin/codex-exec-server",
            "/opt/homebrew/Cellar/codex/0.174.0/bin/rg", "/Users/me/.codex/packages/notes.txt",
        ]
        for path in others { #expect(!MemoryGuard.isAgentPath(path), "\(path)") }
    }

    @Test func `a stop skipped because the process could not be identified is tried again at the next sample`() {
        final class Calls: @unchecked Sendable { var count = 0 }
        let calls = Calls()
        var guardian = engine()
        var sent: [[Int32]] = []
        for pass in 0..<3 {
            var signals: [Int32] = []
            for verdict in guardian.scan(session(31), now: Double(pass)).verdicts {
                // Both reads of the first pass fail (the pid is asked about twice, with signal 0 in between).
                let lookup: ProcessIdentity.Lookup = { _ in
                    calls.count += 1
                    return calls.count <= 2 ? nil : identity()
                }
                let outcome = GuardStop.perform(verdict, me: me, ownPid: app, lookup: lookup, eligible: { _ in .stoppable }, command: { _ in [] }) { _, signal in
                    if signal != 0 { signals.append(signal) }
                    return 0
                }
                if outcome == .skipped { guardian.retry(verdict) }
            }
            sent.append(signals)
        }
        #expect(sent == [[], [SIGSTOP, SIGKILL], []])
    }

    @Test func `the memory is read only for the processes that are judged`() {
        var guardian = engine()
        var read: [Int32] = []
        let processes = session(1) + [process(70, parent: 1, "/usr/bin/python3", gb: 40), process(app, parent: 100, "/x/FanMonitor")]
        let scan = guardian.scan(processes, now: 0) { process in
            read.append(process.pid)
            return 31 * MemoryGuard.gigabyte
        }
        #expect(read == [110, 120] && scan.verdicts.map(\.footprint) == [31 * MemoryGuard.gigabyte, 31 * MemoryGuard.gigabyte])
    }

    @Test func `a warning reads a small process again after half the window and a big one or an agent command at every pass`() {
        var guardian = engine(warn: true)
        var sizes: [Int32: Double] = [70: 4, 71: 6]
        let processes = session(1) + [process(70, parent: 1, "/usr/bin/small"), process(71, parent: 1, "/usr/bin/big")]
        var reads: [[Int32]] = [], verdicts: [MemoryGuard.Verdict] = []
        for pass in 0..<5 {
            var read: [Int32] = []
            if pass == 3 { sizes[70] = 25 }
            verdicts += guardian.scan(processes, now: Double(pass)) { process in
                read.append(process.pid)
                return UInt64((sizes[process.pid] ?? 0.1) * Double(MemoryGuard.gigabyte))
            }.verdicts
            reads.append(read)
        }
        #expect(reads == [[100, 110, 120, 70, 71], [110, 120, 71], [110, 120, 71], [100, 110, 120, 70, 71], [110, 120, 70, 71]])
        // The size of four seconds ago is still within the window: the growth counts from it, at the second pass over the rules.
        #expect(verdicts.map(\.process.pid) == [70] && verdicts.first?.action == .warn && verdicts.first?.growth == 21 * MemoryGuard.gigabyte)
    }

    @Test func `a dry run marks its verdicts and sends no signal`() {
        var guardian = engine()
        guardian.dryRun = true
        let verdict = guardian.scan(session(31), now: 0).verdicts[0]
        #expect(verdict.action == .stop && verdict.dryRun)
        var sent: [Int32] = []
        let outcome = GuardStop.perform(verdict, me: me, ownPid: app, lookup: { _ in identity() }, eligible: { _ in .stoppable }, command: { _ in ["git"] }) { _, signal in
            sent.append(signal)
            return 0
        }
        #expect(outcome == .skipped && sent.isEmpty)
    }
}

private func identity(start: Int64 = 1, uid: UInt32 = me) -> ProcessIdentity {
    ProcessIdentity(startSeconds: start, startMicroseconds: 0, uid: uid, name: "git")
}

struct GuardStopTests {
    private func verdict(_ action: MemoryGuard.Action = .stop, pid: Int32 = 120, uid: UInt32 = me, growth: Double = 7) -> MemoryGuard.Verdict {
        MemoryGuard.Verdict(
            action: action, dryRun: false, process: process(pid, parent: 110, "/usr/bin/git", uid: uid), footprint: 22 * MemoryGuard.gigabyte,
            growth: UInt64(growth * Double(MemoryGuard.gigabyte)), growing: growth >= 6, chain: "git(120) <- zsh(110) <- Claude Code 2.1.334(100)")
    }

    /// What the pid holds at each lookup in turn, the last answer for good.
    private final class Lookups: @unchecked Sendable {
        var answers: [ProcessIdentity?]
        var count = 0
        init(_ answers: [ProcessIdentity?]) { self.answers = answers }
        func next() -> ProcessIdentity? {
            count += 1
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }

    /// Signal 0 sends nothing: it asks whether the pid has a process, which `alive` answers. `frozenAt` is the clock
    /// at the SIGSTOP, in the seconds the identities start at.
    private func perform(
        _ verdict: MemoryGuard.Verdict, lookups: [ProcessIdentity?] = [identity()], alive: Bool = true, frozenAt: Double = 1.5,
        answers: [GuardProtection.Answer] = [.stoppable]
    ) -> (outcome: GuardStop.Outcome, sent: [String], lookups: Int) {
        var sent: [String] = [], answers = answers
        let turns = Lookups(lookups)
        let outcome = GuardStop.perform(
            verdict, me: me, ownPid: app, clock: { frozenAt }, lookup: { _ in turns.next() },
            eligible: { _ in answers.count > 1 ? answers.removeFirst() : answers[0] }, command: { _ in ["git", "grep", "-E", "x"] }
        ) { pid, signal in
            guard signal != 0 else {
                errno = ESRCH
                return alive ? 0 : -1
            }
            sent.append("\(signal == SIGSTOP ? "STOP" : signal == SIGKILL ? "KILL" : signal == SIGCONT ? "CONT" : "?") \(pid)")
            return 0
        }
        return (outcome, sent, turns.count)
    }

    @Test func `a stop freezes the process and reads its command and kills it`() {
        let stop = perform(verdict())
        #expect(stop.outcome == .stopped(command: ["git", "grep", "-E", "x"]) && stop.sent == ["STOP 120", "KILL 120"])
    }

    @Test func `nothing is sent for a warning or another user or the app or a pid that changed hands`() {
        #expect(perform(verdict(.warn)).sent.isEmpty)
        #expect(perform(verdict(uid: 0), lookups: [identity(uid: 0)]).sent.isEmpty)
        #expect(perform(verdict(pid: app)).sent.isEmpty)
        #expect(perform(verdict(pid: 1)).sent.isEmpty)
        #expect(perform(verdict(), lookups: [identity(start: 2)]).sent.isEmpty)
        let unread = perform(verdict(), lookups: [nil])
        #expect(unread.outcome == .skipped && unread.sent.isEmpty)
    }

    // It used to expect a SIGCONT here: that went to the newcomer, which never got the SIGSTOP and may be stopped by its owner.
    @Test func `a pid that changes hands after the freeze gets no signal`() {
        let newcomer = perform(verdict(), lookups: [identity(), identity(start: 2)])
        #expect(newcomer.outcome == .skipped && newcomer.sent == ["STOP 120"])
    }

    @Test func `a process that took the pid before the freeze is the one frozen and is let go`() {
        let frozen = perform(verdict(), lookups: [identity(), identity(start: 2)], frozenAt: 3)
        #expect(frozen.outcome == .skipped && frozen.sent == ["STOP 120", "CONT 120"])
    }

    @Test func `a frozen process whose identity cannot be read is let go and never killed`() {
        let afterFreeze = perform(verdict(), lookups: [identity(), nil])
        #expect(afterFreeze.outcome == .skipped && afterFreeze.sent == ["STOP 120", "CONT 120"])
        let beforeKill = perform(verdict(), lookups: [identity(), identity(), nil])
        #expect(beforeKill.outcome == .skipped && beforeKill.sent == ["STOP 120", "CONT 120"])
    }

    @Test func `a frozen pid that no process has any more gets no signal`() {
        let gone = perform(verdict(), lookups: [identity(), nil], alive: false)
        #expect(gone.outcome == .skipped && gone.sent == ["STOP 120"])
    }

    @Test func `a pid that changes hands after the command was read is not killed`() {
        let late = perform(verdict(), lookups: [identity(), identity(), identity(start: 2)])
        #expect(late.outcome == .skipped && late.sent == ["STOP 120"] && late.lookups == 3)
    }

    @Test func `a real child whose identity cannot be read before the kill runs on`() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let pid = child.processIdentifier
        defer { kill(pid, SIGKILL); child.waitUntilExit() }
        let real = try #require(ProcessIdentity.current(pid))
        let target = GuardProcess(
            pid: pid, ppid: getpid(), startSeconds: UInt64(real.startSeconds), startMicroseconds: UInt64(real.startMicroseconds),
            path: "/bin/sleep", uid: getuid(), startsCommands: false)
        let stop = MemoryGuard.Verdict(action: .stop, dryRun: false, process: target, footprint: 0, growth: 0, growing: false, chain: "")
        let turns = Lookups([real, real, nil])
        let outcome = GuardStop.perform(stop, lookup: { _ in turns.next() }, eligible: { _ in .stoppable }, command: { _ in [] })
        #expect(outcome == .skipped && child.isRunning)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        #expect(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status != UInt32(SSTOP))
    }

    @Test func `a check without an answer sends nothing and after the freeze lets the process go`() {
        let before = perform(verdict(), answers: [.inconclusive])
        #expect(before.outcome == .inconclusive && before.sent.isEmpty)
        let after = perform(verdict(), answers: [.stoppable, .inconclusive])
        #expect(after.outcome == .inconclusive && after.sent == ["STOP 120", "CONT 120"])
        let settled = perform(verdict(), answers: [.stoppable, .protected])
        #expect(settled.outcome == .protected && settled.sent == ["STOP 120", "CONT 120"])
    }

    @Test func logSkipsArgumentsWhenSettingPrivatePermissionsFails() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        try Data("existing".utf8).write(to: path)
        GuardLog.append("new command", to: path.path, setMode: { _, _ in -1 })
        #expect(try String(contentsOf: path, encoding: .utf8) == "existing")
    }

    @Test func `the log is private even when it was there with another mode`() throws {
        let folder = NSTemporaryDirectory() + "guard-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder + "/guard.log"
        #expect(FileManager.default.createFile(atPath: path, contents: Data("old\n".utf8), attributes: [.posixPermissions: 0o644]))
        GuardLog.append("new", to: path)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o600)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "old\nnew\n")
        try FileManager.default.removeItem(atPath: folder)
    }

    @Test func `a log past its cap moves to guard.log.old and both files stay private`() throws {
        let folder = NSTemporaryDirectory() + "guard-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/guard.log", old = path + ".old", line = String(repeating: "x", count: 40)
        func text(_ file: String) -> String? { try? String(contentsOfFile: file, encoding: .utf8) }
        func mode(_ file: String) -> Int? { (try? FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? NSNumber)?.intValue }
        // A log from before, readable by others. Under the cap it grows, and a line that crosses the cap is kept whole.
        #expect(FileManager.default.createFile(atPath: path, contents: Data("before\n".utf8), attributes: [.posixPermissions: 0o644]))
        GuardLog.append(line, to: path, cap: 64)
        GuardLog.append(line, to: path, cap: 64)
        #expect(text(path) == "before\n\(line)\n\(line)\n" && text(old) == nil)
        // Past the cap the next line starts a new file.
        GuardLog.append("next", to: path, cap: 64)
        #expect(text(path) == "next\n" && text(old) == "before\n\(line)\n\(line)\n")
        #expect(mode(path) == 0o600 && mode(old) == 0o600)
        // A link left at guard.log.old is replaced, never followed.
        let target = folder + "/elsewhere"
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: target))
        try FileManager.default.removeItem(atPath: old)
        try FileManager.default.createSymbolicLink(atPath: old, withDestinationPath: target)
        GuardLog.append(String(repeating: "y", count: 70), to: path, cap: 64)
        GuardLog.append("after the link", to: path, cap: 64)
        #expect(text(target) == "mine\n" && text(path) == "after the link\n")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: old)) == nil && mode(old) == 0o600)
        // A folder in the way of guard.log.old: the log is emptied, so the cap holds all the same.
        try FileManager.default.removeItem(atPath: old)
        try FileManager.default.createDirectory(atPath: old + "/in-the-way", withIntermediateDirectories: true)
        GuardLog.append(String(repeating: "z", count: 70), to: path, cap: 64)
        GuardLog.append("after the folder", to: path, cap: 64)
        #expect(text(path) == "after the folder\n")
    }

    @Test func `the log line keeps the end of a long command`() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let command = ["sh", "-c", String(repeating: "x", count: 5000), "the-end"]
        let line = GuardLog.killed(verdict(), command: command, at: Date(timeIntervalSince1970: 0), timeZone: utc)
        #expect(line.contains("the-end | git(120)") && line.count > 5000)
    }

    @Test func `the log line has the size and the growth and the command and the chain`() throws {
        let date = Date(timeIntervalSince1970: 1_796_480_407)
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(GuardLog.killed(verdict(), command: ["git", "grep", "-E", "a\nb"], at: date, timeZone: utc)
            == "2026-12-05 14:20:07 KILLED pid=120 22.0 GB (+7.0 GB) | git grep -E a b | git(120) <- zsh(110) <- Claude Code 2.1.334(100)")
        #expect(GuardLog.killed(verdict(), command: [], at: date, timeZone: utc).contains("| /usr/bin/git |"))
        let path = NSTemporaryDirectory() + "guard-\(UUID().uuidString)/guard.log"
        GuardLog.append("one", to: path)
        GuardLog.append("two", to: path)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "one\ntwo\n")
        try FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    @Test func `the notification names the command without its arguments`() {
        let stop = GuardNotice.text(verdict(), name: GuardNotice.name(verdict(), command: ["/usr/bin/git", "grep", "/Users/me/secret"]))
        #expect(stop.title == "Stopped git")
        #expect(stop.body == "An AI agent started it and its memory reached 22.0 GB, 7.0 GB more than 5 seconds earlier.")
        let hard = GuardNotice.text(verdict(growth: 0), name: GuardNotice.name(verdict(), command: []))
        #expect(hard.title == "Stopped git" && hard.body == "An AI agent started it and its memory reached 22.0 GB.")
        let warn = GuardNotice.text(verdict(.warn), name: "java")
        #expect(warn.title == "java is using 22.0 GB of memory")
        #expect(warn.body == "It grew by 7.0 GB in 5 seconds. Fan Monitor didn’t stop it: you can quit it in the Processes tab.")
    }

    @Test func `memguard keeps the first switch off and leaves the second alone`() {
        #expect(GuardSettings.resolved(stopCommands: true, warnAll: true, memguard: true) == GuardSettings(stopCommands: false, warnAll: true, memguard: true))
        #expect(GuardSettings.resolved(stopCommands: true, warnAll: false, memguard: false) == GuardSettings(stopCommands: true, warnAll: false, memguard: false))
        #expect(GuardSettings() == GuardSettings(stopCommands: false, warnAll: false, memguard: false))
    }
}

struct MemguardTests {
    private let script = "/Users/me/.local/share/memguard/memguard.py"

    @Test func `memguard's plist alone does not take the agents' commands and its process does`() {
        func stopped(_ extra: [GuardProcess]) -> [Int32] {
            var guarder = engine()
            guarder.options.agentsGuardedElsewhere = true
            return guarder.scan(session(31) + extra, now: 0).verdicts.filter { $0.action == .stop }.map(\.process.pid)
        }
        // Unloaded or disabled, the LaunchAgent leaves its plist behind and nobody watches the agents' commands.
        #expect(stopped([]) == [120])
        #expect(stopped([process(300, parent: 1, "/usr/bin/python3")]) == [120])
        #expect(stopped([memguardProcess]).isEmpty)
        // Another user's memguard watches that user's agents.
        var theirs = memguardProcess
        theirs.uid = 502
        #expect(stopped([theirs]) == [120])
    }

    @Test func `a process is memguard when it runs what the LaunchAgent starts`() {
        let program = ["/usr/bin/python3", script]
        #expect(Memguard.isRun(by: ["/Library/Developer/CommandLineTools/usr/bin/python3", script], program: program))
        #expect(!Memguard.isRun(by: ["/usr/bin/python3", script, "--list"], program: program))
        #expect(!Memguard.isRun(by: ["/usr/bin/vim", "notes.py"], program: program))
        #expect(!Memguard.isRun(by: [], program: program) && !Memguard.isRun(by: ["memguard"], program: ["memguard"]))
    }

    @Test func `memguard counts as running only while a process of this user runs its script`() async throws {
        let folder = NSTemporaryDirectory() + "memguard-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let script = folder + "/memguard.py", plist = folder + "/local.memguard.plist"
        try "import time\ntime.sleep(30)\n".write(toFile: script, atomically: true, encoding: .utf8)
        #expect(Memguard.program(plist: plist) == nil && !Memguard.isRunning { Memguard.program(plist: plist) })
        try #require((["Label": "local.memguard", "ProgramArguments": ["/usr/bin/python3", script]] as NSDictionary).write(toFile: plist, atomically: true))
        #expect(Memguard.program(plist: plist) == ["/usr/bin/python3", script])
        // The plist is there and nothing runs it.
        #expect(!Memguard.isRunning { Memguard.program(plist: plist) })
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = [script]
        try child.run()
        defer { child.terminate() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !Memguard.isRunning(program: { Memguard.program(plist: plist) }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(Memguard.isRunning { Memguard.program(plist: plist) })
        child.terminate()
        child.waitUntilExit()
        #expect(!Memguard.isRunning { Memguard.program(plist: plist) })
    }
}

struct GuardSamplerTests {
    @Test func `the sample has this process with its parent and path and start time and its memory can be read`() throws {
        var sampler = GuardSampler()
        let mine = try #require(sampler.sample().first { $0.pid == getpid() })
        let identity = try #require(ProcessIdentity.current(getpid()))
        #expect(mine.ppid == getppid() && mine.uid == getuid() && mine.path.hasPrefix("/") && mine.footprint == nil)
        #expect(Int64(mine.startSeconds) == identity.startSeconds && Int64(mine.startMicroseconds) == identity.startMicroseconds)
        #expect((GuardSampler.footprint(of: getpid()) ?? 0) > 1_000_000)
        // The second pass comes from the cache and says the same.
        #expect(sampler.sample().first { $0.pid == getpid() } == mine)
    }
}

struct CommandScopeTests {
    private let shell = process(50, parent: 1, "/bin/zsh")
    private func stopped(_ children: [GuardProcess], elsewhere: Bool = false) -> [Int32] {
        var guarder = engine()
        guarder.options.scope = .anyCommand
        guarder.options.agentsGuardedElsewhere = elsewhere
        return guarder.scan([shell] + children + (elsewhere ? [memguardProcess] : []), now: 0).verdicts.filter { $0.action == .stop }.map(\.process.pid)
    }

    @Test func shellAndTerminalDescendantsAreIncludedEvenWithoutAnAgent() {
        let term = process(60, parent: 1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal")
        #expect(stopped([term, process(61, parent: 60, "/usr/local/bin/tool", gb: 30),
                         process(62, parent: 50, "/usr/bin/make"), process(63, parent: 62, "/usr/bin/git", gb: 30),
                         process(64, parent: 1, "/usr/bin/git", gb: 31)]) == [61, 63])
    }

    @Test(arguments: [
        "/Applications/GUI.app/Contents/MacOS/GUI", "/Applications/test.APP/Contents/Helpers/worker",
        "/System/Library/PrivateFrameworks/Example", "/usr/libexec/syspolicyd", "/tmp/FanMonitor", "/sbin/launchd", "",
    ])
    func protectedPathsUnderAnAgentOrShell(_ path: String) {
        #expect(stopped([process(70, parent: 50, path, gb: 40)]).isEmpty)
        var agentsOnly = engine()
        #expect(agentsOnly.scan(session(1) + [process(70, parent: 100, path, gb: 40)], now: 0).verdicts.isEmpty)
    }

    static let xcodeGit = "/Applications/Xcode.app/Contents/Developer/usr/bin/git"

    @Test(arguments: [
        xcodeGit, "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend",
        "/Applications/Xcode-beta.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/bin/tool",
    ])
    func xcodeToolchainCommandsAreStoppedUnderAShellOrAnAgent(_ path: String) {
        #expect(stopped([process(70, parent: 50, path, gb: 40)]) == [70])
        var agentsOnly = engine()
        #expect(agentsOnly.scan(session(1) + [process(70, parent: 110, path, gb: 40)], now: 0).verdicts.map(\.process.pid) == [70])
        #expect(!process(70, parent: 50, path).hasProtectedPath)
    }

    @Test func anXcodeToolchainCommandOutsideTheScopeIsNotStopped() {
        var guarder = engine()
        guarder.options.scope = .anyCommand
        let sample = [shell, process(70, parent: 1, Self.xcodeGit, gb: 40), process(71, parent: 50, Self.xcodeGit, gb: 40)]
        #expect(guarder.scan(sample, now: 0).verdicts.map(\.process.pid) == [71])
    }

    @Test(arguments: [
        "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
        "/Applications/Xcode.app/Contents/MacOS/Xcode",
        "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator",
        "/Applications/Xcode.app/Contents/Developer/Library/Xcode/Agents/xcodebuild-helper",
        "/Applications/Xcode.app/Contents/Developer/Platforms/Some.platform/Library/Service.xpc/Contents/MacOS/Service",
        "/Applications/Tool.app/Contents/Helpers/Inner.app/Contents/Developer/usr/bin/tool",
        "/Applications/Xcode.app/Contents/SharedFrameworks/Example.framework/Versions/A/XPCServices/Example.xpc/Contents/MacOS/Example",
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Library/Extension.appex/Contents/MacOS/Extension",
    ])
    func appsAndTheirHelpersStayProtectedAndAreOnlyWarnedAbout(_ path: String) {
        var guarder = engine(warn: true)
        guarder.options.scope = .anyCommand
        let sample = [shell, process(70, parent: 50, path, gb: 40)]
        #expect(guarder.scan(sample, now: 0).verdicts.isEmpty)
        let warned = guarder.scan(sample, now: 1).verdicts
        #expect(warned.map(\.process.pid) == [70] && warned.first?.action == .warn)
    }

    @Test func liveChecksRefuseNoXcodeToolchainCommandForItsPath() throws {
        var guarder = engine()
        let verdict = try #require(guarder.scan([process(100, parent: 1, claude), process(110, parent: 100, "/bin/zsh"),
                                                 process(120, parent: 110, Self.xcodeGit, gb: 31)], now: 0).verdicts.first)
        var sent: [Int32] = []
        let outcome = GuardStop.perform(verdict, me: me, ownPid: app, lookup: { _ in identity() }, eligible: { _ in .stoppable },
                                        command: { _ in ["git", "grep"] }) { _, sig in
            sent.append(sig)
            return 0
        }
        #expect(outcome == .stopped(command: ["git", "grep"]) && sent == [SIGSTOP, SIGKILL])
    }

    @Test func rootOtherUsersAndFanMonitorAreExcluded() {
        #expect(stopped([process(70, parent: 50, "/bin/cat", gb: 40, uid: 0)]).isEmpty)
        #expect(stopped([process(70, parent: 50, "/bin/cat", gb: 40, uid: 502)]).isEmpty)
        #expect(stopped([process(app, parent: 50, "/bin/cat", gb: 40)]).isEmpty)
    }

    @Test func agentsUnderAShellAreProtectedAndMemguardOwnsOnlyTheirCommands() {
        let tree = [process(60, parent: 50, claude, gb: 40), process(61, parent: 60, "/bin/cat", gb: 31),
                    process(62, parent: 50, "/usr/bin/git", gb: 30), process(63, parent: 60, codex, gb: 40)]
        #expect(stopped(tree) == [61, 62])
        #expect(stopped(tree, elsewhere: true) == [62])
        #expect(GuardSettings.resolved(stopCommands: true, warnAll: false, memguard: true, scope: .anyCommand).stopCommands)
    }

    @Test func eligibilityIsCheckedBeforeAnySignalAndAgainBeforeKill() throws {
        var guarder = engine()
        let verdict = try #require(guarder.scan(session(31), now: 0).verdicts.first)
        for permitted: [GuardProtection.Answer] in [[.protected], [.stoppable, .protected]] {
            var checks = permitted, sent: [Int32] = []
            let outcome = GuardStop.perform(verdict, me: me, ownPid: app, lookup: { _ in identity() },
                                            eligible: { _ in checks.removeFirst() }, command: { _ in [] }) { _, sig in
                sent.append(sig)
                return 0
            }
            #expect(outcome == .protected && sent == (permitted.count == 1 ? [] : [SIGSTOP, SIGCONT]))
        }
    }

    @Test func scriptAgentInATerminalAndItsCommandsBelongToMemguard() {
        let node = "/opt/homebrew/bin/node"
        var agent = process(60, parent: 50, node, gb: 40)
        agent.scriptAgent = GuardSampler.isScriptAgent(path: node, argv: ["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"])
        #expect(agent.scriptAgent)
        #expect(GuardSampler.isScriptAgent(path: node, argv: ["node", "/home/me/node_modules/@anthropic-ai/claude-code/cli.js"]))
        #expect(!GuardSampler.isScriptAgent(path: node, argv: ["node", "build.js", "codex"]))
        let cli = "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        #expect(GuardSampler.isScriptAgent(path: node, argv: ["node", "--require", "setup.js", cli]))
        #expect(!GuardSampler.isScriptAgent(path: node, argv: ["node", "--require", "setup.js", "build.js", "codex"]))
        #expect(GuardSampler.isScriptAgent(path: node, argv: nil, protectingTarget: true))
        #expect(!GuardSampler.isScriptAgent(path: node, argv: nil))
        #expect(GuardSampler.isScriptAgent(path: node, argv: ["node", "--unknown-option", "arg", cli], protectingTarget: true))
        let child = process(61, parent: 60, "/usr/bin/git", gb: 31)
        #expect(stopped([agent, child]) == [61])
        #expect(stopped([agent, child], elsewhere: true).isEmpty)
    }

    @Test(arguments: ["node", "bun"])
    func onlyTheNativeCodexProcessMakesItsChildrenAgentCommands(host: String) {
        for script in ["/tmp/tool/codex", "/usr/local/lib/node_modules/@openai/codex/bin/codex.js"] {
            var launcher = process(60, parent: 50, "/opt/homebrew/bin/" + host, gb: 40)
            let argv = [host, script]
            launcher.scriptAgent = GuardSampler.isScriptAgent(path: launcher.path, argv: argv)
            let command = process(61, parent: 60, "/usr/bin/git", gb: 31)
            var agentsOnly = engine()
            let unrelated = agentsOnly.scan([shell, launcher, command], now: 0)
            #expect(unrelated.agents.isEmpty && unrelated.verdicts.isEmpty)
            #expect(GuardSampler.isScriptAgent(path: launcher.path, argv: argv, protectingTarget: true))

            let native = process(62, parent: 60, codex)
            let agentCommand = process(63, parent: 62, "/usr/bin/git", gb: 31)
            let actual = agentsOnly.scan([shell, launcher, native, agentCommand], now: 1)
            #expect(actual.agents == [62] && actual.verdicts.map(\.process.pid) == [63])
        }
    }

    @Test func aProtectedGUICommandStillReceivesTheExistingWarnings() throws {
        var guarder = engine(warn: true)
        guarder.options.scope = .anyCommand
        let gui = process(70, parent: 50, "/Applications/Tool.app/Contents/MacOS/Tool", gb: 40)
        let bare = process(71, parent: 50, "/usr/local/bin/tool", gb: 40)
        let sample = [shell, gui, bare]
        let first = try #require(guarder.scan(sample, now: 0).verdicts.first)
        #expect(first.process.pid == bare.pid && first.action == .stop)
        guarder.protect(first)
        let two = guarder.scan(sample, now: 1).verdicts
        let three = guarder.scan(sample, now: 2).verdicts
        #expect(two.map(\.process.pid) == [gui.pid] && two.first?.action == .warn)
        #expect(three.map(\.process.pid) == [bare.pid] && three.first?.action == .warn)
    }

    @Test func kernelSystemProcessIsExcludedEvenUnderAnAgent() {
        var system = process(70, parent: 50, "/usr/bin/helper", gb: 40)
        system.systemProcess = true
        #expect(stopped([system]).isEmpty)
    }

    /// A sleep command of ours, and what the guard reads of it, for the live eligibility tests.
    private func withOurSleep(_ body: (GuardProcess) throws -> Void) throws {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["5"]
        try sleep.run()
        defer { if sleep.isRunning { sleep.terminate() }; sleep.waitUntilExit() }
        var sampler = GuardSampler()
        try body(try #require(sampler.sample().first { $0.pid == sleep.processIdentifier }))
    }

    /// Runs everywhere: the live checks of a real process, with the WindowServer answer given.
    @Test func liveEligibilityFollowsTheWindowServerAnswerForOurSleepCommand() throws {
        try withOurSleep { child in
            #expect(GuardProtection.check(child) { _ in .headless } == .stoppable)
            #expect(GuardProtection.check(child) { _ in .inconclusive } == .inconclusive)
            #expect(GuardProtection.check(child) { _ in .client } == .protected)
        }
    }

    /// The premise of the vmmap tests: vmmap reads this test process at all. A CI runner may refuse it, which the
    /// guard takes as no answer and stops nothing (aGUICheckWithoutAnAnswerStopsNothingAndIsAskedAgainFurtherApart).
    /// vmmap is asked without the probe: a probe that no longer works fails the tests, it does not skip them.
    static let vmmapAnswers: Bool = {
        let vmmap = Process()
        vmmap.executableURL = URL(fileURLWithPath: "/usr/bin/vmmap")
        vmmap.arguments = ["-wide", String(getpid()), "0x1000"]
        vmmap.standardOutput = FileHandle.nullDevice
        vmmap.standardError = FileHandle.nullDevice
        guard (try? vmmap.run()) != nil else { return false }
        vmmap.waitUntilExit()
        return vmmap.terminationStatus == 0
    }()

    /// vmmap's real answer, with a limit that only bounds a hang: a loaded Mac makes vmmap slow, not wrong.
    @Test(.enabled(if: CommandScopeTests.vmmapAnswers, "vmmap cannot read processes here"))
    func liveEligibilityAcceptsOurSleepCommand() throws {
        try withOurSleep { child in
            #expect(WindowServerClient.probe(child.pid, limit: 10) == .headless)
            #expect(GuardProtection.check(child) { WindowServerClient.probe($0, limit: 10) } == .stoppable)
        }
    }

    /// This test process has AppKit loaded, as the app does.
    @Test(.enabled(if: CommandScopeTests.vmmapAnswers, "vmmap cannot read processes here"))
    func liveProbeFindsAWindowServerClient() {
        #expect(WindowServerClient.probe(getpid(), limit: 10) == .client)
    }

    /// Only reads the list of a GUI login session: no window is opened, and window names are never asked for.
    @Test(.enabled(if: CGSessionCopyCurrentDictionary() != nil, "no GUI session here"))
    func `the live window list names every owner and tells a client from a process without windows`() throws {
        let owners = try #require(WindowServerClient.windowOwners())
        let owner = try #require(owners.first)
        #expect(WindowServerClient.windows(of: owner, limit: 10) == .client)
        try withOurSleep { #expect(WindowServerClient.windows(of: $0.pid, limit: 10) == .headless) }
    }

    @Test func `a process that owns a window is a client and a window list that cannot be read is no answer`() {
        #expect(WindowServerClient.windows(of: 70, limit: 10) { [70, 71] } == .client)
        #expect(WindowServerClient.windows(of: 70, limit: 10) { [71] } == .headless)
        #expect(WindowServerClient.windows(of: 70, limit: 10) { nil } == .inconclusive)
    }

    @Test func `a system service that hangs gives no answer in time and holds one thread and is asked again once it answers`() {
        let services = BoundedQuestion(), hang = DispatchSemaphore(value: 0), asked = OSAllocatedUnfairLock(initialState: 0)
        let start = ContinuousClock.now
        #expect(services.ask(limit: 0.2) { hang.wait() } == nil)
        // While the first question hangs no other one starts.
        for _ in 0..<3 { #expect(services.ask(limit: 0.05) { asked.withLock { $0 += 1 } } == nil) }
        #expect(asked.withLock { $0 } == 0 && ContinuousClock.now - start < .seconds(5))
        hang.signal()
        #expect(services.ask(limit: 10) { 7 } == 7)
    }

    @Test func aGUICheckWithoutAnAnswerStopsNothingAndIsAskedAgainFurtherApart() throws {
        var guarder = engine(warn: true)
        let sample = session(31)
        let first = try #require(guarder.scan(sample, now: 0).verdicts.first)
        #expect(first.action == .stop)
        guarder.postpone(first, now: 0)
        #expect(guarder.scan(sample, now: 1).verdicts.isEmpty)
        let second = try #require(guarder.scan(sample, now: 2).verdicts.first)
        #expect(second.action == .stop && second.process.pid == 120)
        guarder.postpone(second, now: 2)
        // Four seconds this time. Meanwhile it is not stopped, and the warning switch applies at the second pass in a row.
        #expect(guarder.scan(sample, now: 3).verdicts.isEmpty)
        #expect(guarder.scan(sample, now: 4).verdicts.map(\.action) == [.warn])
        #expect(guarder.scan(sample, now: 5).verdicts.isEmpty)
        #expect(guarder.scan(sample, now: 6).verdicts.map(\.action) == [.stop])
        #expect((1...8).map(MemoryGuard.recheckDelay) == [2, 4, 8, 16, 32, 60, 60, 60])
    }

    @Test func aWindowServerCheckThatTimesOutOrFailsGivesNoAnswer() throws {
        let tool = NSTemporaryDirectory() + "slow-vmmap-\(UUID().uuidString.prefix(8))"
        try "#!/bin/sh\nexec /bin/sleep 5\n".write(toFile: tool, atomically: true, encoding: .utf8)
        defer { unlink(tool) }
        #expect(chmod(tool, 0o755) == 0)
        let start = ContinuousClock.now
        #expect(WindowServerClient.probe(getpid(), tool: tool, limit: 0.2) == .inconclusive)
        // The tool sleeps 5 s: under 4 s means it was not waited for, however slow the machine.
        #expect(ContinuousClock.now - start < .seconds(4))
        #expect(WindowServerClient.probe(getpid(), tool: "/usr/bin/false") == .inconclusive)
        #expect(WindowServerClient.probe(getpid(), tool: tool + ".missing") == .inconclusive)
    }

    @Test func windowServerClientsAndUnknownMappingsAreProtected() {
        let kit = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"
        #expect(WindowServerClient.answer("--->  __TEXT     123-456 r-x/r-x " + kit) == .client)
        #expect(WindowServerClient.answer("vmmap: could not read process") == .inconclusive)
        #expect(WindowServerClient.answer("    unused __TEXT   abc-def unused " + kit) == .inconclusive)
        #expect(WindowServerClient.answer("--->  __TEXT     123-456 r-x/r-x /usr/lib/other.dylib") == .inconclusive)
        #expect(WindowServerClient.answer("--->  __TEXT     123-456 r-x/r-x /System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight") == .inconclusive)
        #expect(WindowServerClient.answer("--->  unused __TEXT   123-456   r-x/r-x    unused " + kit) == .headless)
    }
}

/// Paths as proc_pidpath gives them: a framework build of Python never runs from its bin folder or from /usr/bin/python3.
struct FrameworkPythonTests {
    private static let tail = "/Versions/3.15/Resources/Python.app/Contents/MacOS/Python"
    private static let homebrew = "/opt/homebrew/Cellar/python@3.15/3.15.2/Frameworks/Python.framework\(tail)"
    private static let xcode = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
    private static let installs: [String] = [
        homebrew, xcode, "/Applications/Xcode-beta.app/Contents/Developer/Library/Frameworks/Python3.framework\(tail)",
        "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python",
        "/Library/Frameworks/Python.framework\(tail)", "/Users/me/.pyenv/versions/3.15.2/Python.framework\(tail)",
    ]
    private static let lookAlikes: [String] = [
        // Inside another app, or elsewhere inside Xcode.
        "/Applications/Foo.app/Contents/Frameworks/Python.framework\(tail)",
        "/Applications/Foo.APP/Contents/Frameworks/Python.framework\(tail)",
        "/Applications/Foo.app/Contents/Developer/Library/Frameworks/Python3.framework\(tail)",
        "/Applications/Xcode.app/Contents/Frameworks/Python3.framework\(tail)",
        "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Inner.app/Contents/Frameworks/Python3.framework\(tail)",
        "/Applications/Foo.app/Contents/Resources/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework\(tail)",
        "/Library/Foo.appex/Contents/Frameworks/Python.framework\(tail)", "/Library/Foo.plugin/Contents/Frameworks/Python.framework\(tail)",
        "/Library/Foo.xpc/Contents/Frameworks/Python.framework\(tail)",
        "/System/Library/Frameworks/Python.framework\(tail)",
        // Not Python's own app in its framework, or something more after it.
        "/opt/homebrew/Python.app/Contents/MacOS/Python", "/opt/tools/Resources/Python.app/Contents/MacOS/Python",
        "/opt/tools/NotPython.framework\(tail)", "/opt/tools/Python.framework/Resources/Python.app/Contents/MacOS/Python",
        "/opt/tools/Python.framework/Versions/Foo.app/Resources/Python.app/Contents/MacOS/Python",
        "/opt/tools/Python.framework/Versions/3.15/Resources/Other.app/Contents/MacOS/Python",
        "/opt/tools/Python.framework/Versions/3.15/Resources/Python.app/Contents/MacOS/Other",
        "/opt/tools/Python.framework/Versions/3.15/extra/Resources/Python.app/Contents/MacOS/Python",
        "/opt/tools/Python.framework\(tail)/Contents/MacOS/tool", "/opt/tools/Python.framework\(tail)/",
        "opt/tools/Python.framework\(tail)",
    ]
    private let shell = process(50, parent: 1, "/bin/zsh")

    private func anyCommand(warn: Bool = false) -> MemoryGuard {
        var guarder = engine(warn: warn)
        guarder.options.scope = .anyCommand
        return guarder
    }

    @Test(arguments: installs)
    func `a framework Python is a command under a shell and under an agent`(_ path: String) {
        #expect(!process(70, parent: 50, path).hasProtectedPath)
        var any = anyCommand()
        #expect(any.scan([shell, process(70, parent: 50, path, gb: 40)], now: 0).verdicts.map(\.action) == [.stop])
        var agentsOnly = engine()
        let scan = agentsOnly.scan(session(1) + [process(70, parent: 110, path, gb: 40)], now: 0)
        #expect(scan.verdicts.map(\.process.pid) == [70] && scan.verdicts.first?.action == .stop)
    }

    @Test(arguments: lookAlikes)
    func `a Python inside another app and a path that only looks like a framework Python stay protected`(_ path: String) {
        var guarder = anyCommand(warn: true)
        let sample = [shell, process(70, parent: 50, path, gb: 40)]
        #expect(guarder.scan(sample, now: 0).verdicts.isEmpty)
        #expect(guarder.scan(sample, now: 1).verdicts.map(\.action) == [.warn])
        var agentsOnly = engine()
        #expect(agentsOnly.scan(session(1) + [process(70, parent: 110, path, gb: 40)], now: 0).verdicts.isEmpty)
    }

    /// 24 Dec: a Homebrew Python script grew to 69 GB in about a minute, and with both switches on it was only warned about.
    @Test(arguments: [CommandScope.anyCommand, .agents])
    func `a Python script that grows past the limits is stopped and not only warned about`(scope: CommandScope) throws {
        var guarder = engine(warn: true)
        guarder.options.scope = scope
        let parents = scope == .agents ? Array(session(0.1).prefix(2)) : [shell]
        var verdicts: [(second: Int, verdict: MemoryGuard.Verdict)] = []
        for second in 0...55 {
            let script = process(70, parent: scope == .agents ? 110 : 50, Self.homebrew, gb: 1.25 * Double(second))
            verdicts += guarder.scan(parents + [script], now: Double(second)).verdicts.map { (second, $0) }
        }
        // 20 GB and 6 GB more than five seconds earlier: the first pass over the limits, and nothing after it.
        #expect(verdicts.map(\.second) == [16] && verdicts.map(\.verdict.action) == [.stop])
        let verdict = try #require(verdicts.first?.verdict)
        var sent: [Int32] = []
        let outcome = GuardStop.perform(verdict, me: me, ownPid: app, lookup: { _ in identity() }, eligible: { _ in .stoppable },
                                        command: { _ in ["python3", "script.py"] }) { _, signal in
            sent.append(signal)
            return 0
        }
        #expect(outcome == .stopped(command: ["python3", "script.py"]) && sent == [SIGSTOP, SIGKILL])
    }

    @Test func `every other protection still covers a framework Python`() {
        func stops(_ python: GuardProcess, others: [GuardProcess] = []) -> [Int32] {
            var guarder = anyCommand()
            return guarder.scan([shell] + others + [python], now: 0).verdicts.map(\.process.pid)
        }
        #expect(stops(process(70, parent: 50, Self.homebrew, gb: 40)) == [70])
        #expect(stops(process(70, parent: 50, Self.homebrew, gb: 40, uid: 0)).isEmpty)
        #expect(stops(process(70, parent: 50, Self.homebrew, gb: 40, uid: 502)).isEmpty)
        var system = process(70, parent: 50, Self.homebrew, gb: 40), agent = system
        system.systemProcess = true
        agent.scriptAgent = true
        #expect(stops(system).isEmpty && stops(agent).isEmpty)
        // Fan Monitor itself, and a child of the app, which no shell started.
        #expect(stops(process(app, parent: 50, Self.homebrew, gb: 40)).isEmpty)
        let monitor = process(app, parent: 1, "/Applications/Fan Monitor.app/Contents/MacOS/FanMonitor")
        #expect(stops(process(70, parent: app, Self.homebrew, gb: 40), others: [monitor]).isEmpty)
        // memguard, which launchd starts with macOS's python3.
        var memguard = process(900, parent: 1, Self.xcode, gb: 40)
        memguard.memguard = true
        #expect(stops(memguard).isEmpty)
    }
}

/// The app's own checks, vmmap and the window list included, on harmless commands started here. No answer is given for
/// them: they are what notices a macOS where the checks no longer tell a command from an app, as 27.3 did with SkyLight.
@Suite(.enabled(if: CommandScopeTests.vmmapAnswers, "vmmap cannot read processes here"))
struct LiveStopTests {
    struct Command: Sendable, CustomTestStringConvertible {
        var executable: String
        var arguments: [String]
        /// Answered with a line of output: the command is then past its start and waits for more.
        var input: String
        var testDescription: String { executable }
    }

    static let pythons = ["/opt/homebrew/bin/python3", "/Applications/Xcode.app/Contents/Developer/usr/bin/python3"]
        .filter { FileManager.default.isExecutableFile(atPath: $0) }
    static let commands = pythons.map { Command(executable: $0, arguments: ["-c", "import sys; print(sys.stdin.readline(), flush=True); sys.stdin.read()"], input: "go\n") }
        + [Command(executable: CommandScopeTests.xcodeGit, arguments: ["hash-object", "--stdin-paths"], input: "/etc/hosts\n")]
        .filter { FileManager.default.isExecutableFile(atPath: $0.executable) }

    /// Runs the command and gives it as the sampler reads it, with a way to send a line and wait for the answer. It ends
    /// when its input closes.
    private func with(_ command: Command, _ body: (Process, GuardProcess, (String) throws -> Void) throws -> Void) throws {
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: command.executable)
        child.arguments = command.arguments
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
        func send(_ line: String) throws {
            try input.fileHandleForWriting.write(contentsOf: Data(line.utf8))
            try #require(!output.fileHandleForReading.availableData.isEmpty)
        }
        try send(command.input)
        var sampler = GuardSampler()
        try body(child, try #require(sampler.sample().first { $0.pid == child.processIdentifier }), send)
    }

    @Test(arguments: commands)
    func `a real command over the limit passes every live check and is stopped`(_ command: Command) throws {
        try with(command) { child, sampled, _ in
            #expect(!sampled.hasProtectedPath)
            #expect(WindowServerClient.probe(sampled.pid, limit: 10) == .headless)
            // Its real path and start time, under a shell and at a size it does not have.
            var target = sampled, shell = process(50, parent: 1, "/bin/zsh")
            target.ppid = shell.pid
            shell.uid = getuid()
            var guarder = MemoryGuard(uid: getuid(), ownPid: getpid())
            guarder.options = MemoryGuard.Options(stopCommands: true, warnAll: true, scope: .anyCommand)
            let verdict = try #require(guarder.scan([shell, target], now: 0) { $0.pid == target.pid ? 31 * MemoryGuard.gigabyte : 0 }.verdicts.first)
            #expect(verdict.action == .stop && verdict.process.pid == child.processIdentifier)
            let outcome = GuardStop.perform(verdict, eligible: { GuardProtection.check($0) { WindowServerClient.probe($0, limit: 10) } })
            guard case .stopped(let argv) = outcome else {
                Issue.record("\(outcome)")
                return
            }
            #expect(argv.dropFirst().elementsEqual(command.arguments))
            child.waitUntilExit()
            #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
        }
    }

    /// A Python with windows (tkinter, PyObjC, matplotlib) has AppKit loaded. Here it is only loaded: no window is opened.
    @Test(arguments: pythons)
    func `a real Python may be stopped until it loads AppKit and is protected from then on`(_ python: String) throws {
        let code = "import sys, ctypes; print(sys.stdin.readline(), flush=True); sys.stdin.readline(); "
            + "ctypes.CDLL('/System/Library/Frameworks/AppKit.framework/AppKit'); print('loaded', flush=True); sys.stdin.read()"
        try with(Command(executable: python, arguments: ["-c", code], input: "go\n")) { _, sampled, send in
            #expect(sampled.path.hasSuffix("/Resources/Python.app/Contents/MacOS/Python"))
            let check = { GuardProtection.check(sampled) { WindowServerClient.probe($0, limit: 10) } }
            #expect(check() == .stoppable)
            try send("load\n")
            #expect(WindowServerClient.probe(sampled.pid, limit: 10) == .client && check() == .protected)
        }
    }
}
