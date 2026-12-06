import Foundation

// The agents and the processes the memory guard watches, with both settings on and the engine in dry run.
// Nothing here can send a signal: the code that does is not compiled in.
@main
enum GuardList {
    static func main() {
        let seconds = max(1, CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 1)
        var sampler = GuardSampler()
        var engine = MemoryGuard(uid: getuid(), ownPid: getpid())
        engine.options = MemoryGuard.Options(stopCommands: true, warnAll: true)
        if CommandLine.arguments.contains("--any-command") { engine.options.scope = .anyCommand }
        engine.dryRun = true
        var processes: [GuardProcess] = [], scan = MemoryGuard.Scan(), verdicts: [MemoryGuard.Verdict] = []
        var first = 0.0, later = 0.0
        for pass in 0..<seconds {
            if pass > 0 { Thread.sleep(forTimeInterval: 1) }
            let before = cpu()
            processes = sampler.sample()
            scan = engine.scan(processes, now: ProcessInfo.processInfo.systemUptime) { GuardSampler.footprint(of: $0.pid) }
            // The first pass reads every path; the ones after it are what the app pays each second.
            if pass == 0 { first = cpu() - before } else { later += cpu() - before }
            verdicts += scan.verdicts
        }
        let gigabyte = Double(MemoryGuard.gigabyte)
        let byPid = Dictionary(processes.map { ($0.pid, $0) }) { first, _ in first }
        for pid in scan.agents { print(String(format: "AGENT %6d %@", pid, byPid[pid]?.path ?? "")) }
        let rows = scan.watched.compactMap { pid in byPid[pid].map { (GuardSampler.footprint(of: pid) ?? 0, $0) } }
            .sorted { ($0.0, $0.1.pid) > ($1.0, $1.1.pid) }
        for (size, process) in rows.prefix(25) {
            print(String(format: "  %6d %7.2f GB  %@", process.pid, Double(size) / gigabyte, process.name))
        }
        print("\(scan.agents.count) agents, \(scan.watched.count) processes watched")
        for verdict in verdicts {
            print(String(
                format: "WOULD %@ pid=%d %.1f GB (+%.1f GB) | %@", verdict.action == .stop ? "STOP" : "WARN", verdict.process.pid,
                Double(verdict.footprint) / gigabyte, Double(verdict.growth) / gigabyte, verdict.chain))
        }
        var line = String(
            format: "dry run: %d verdicts, nothing stopped; %d processes, %d yours; CPU %.2f ms for the first pass",
            verdicts.count, processes.count, processes.filter { $0.uid == getuid() }.count, first * 1000)
        if seconds > 1 { line += String(format: ", %.2f ms for each of the next %d", later * 1000 / Double(seconds - 1), seconds - 1) }
        print(line)
    }

    /// The CPU time this process has used, in seconds.
    static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}
