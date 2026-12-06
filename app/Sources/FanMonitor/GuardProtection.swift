import AppKit

enum GuardProtection {
    /// What the live checks say about stopping a process that is over the memory limit.
    enum Answer: Sendable, Equatable {
        case stoppable
        /// Shown to be one the guard never stops: an app, an agent, a system process, a WindowServer client.
        case protected
        /// The WindowServer check gave no answer this time: no stop now, and no lasting protection either.
        case inconclusive
    }

    /// Called only for a verdict over the memory limit, including once more after SIGSTOP.
    static func check(
        _ process: GuardProcess, windowServer: (Int32) -> WindowServerClient.Answer = { WindowServerClient.probe($0) }
    ) -> Answer {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_flags & UInt32(PROC_FLAG_SYSTEM) == 0, info.pbi_uid == process.uid, info.pbi_ruid == process.uid, info.pbi_svuid == process.uid,
              GuardSampler.path(of: process.pid) == process.path,
              !process.hasProtectedPath, !process.scriptAgent,
              !GuardSampler.isScriptAgent(path: process.path, argv: ProcessArguments.argv(of: process.pid), protectingTarget: true),
              NSRunningApplication(processIdentifier: process.pid) == nil else { return .protected }

        // A second invocation of Claude's binary can be an agent too. Only its embedded rg is a command.
        if MemoryGuard.isAgentPath(process.path) || ["claude", "codex"].contains(process.name) {
            guard process.path.contains(MemoryGuard.claudeFolder),
                  let first = ProcessDetails.argv(of: process.pid)?.first, first.split(separator: "/").last == "rg" else { return .protected }
        }
        switch windowServer(process.pid) {
        case .headless: return .stoppable
        case .client: return .protected
        case .inconclusive: return .inconclusive
        }
    }
}

/// A Quartz client may own no windows and may never register with Launch Services. In that case even the
/// complete window list misses it. Exclude commands that have loaded the WindowServer client library as well.
/// vmmap reads dyld's image list, including for system binaries. Inspect just the one shared-cache address.
/// A different cache (e.g. Rosetta), an inaccessible process or an unfamiliar answer does not authorize a stop.
enum WindowServerClient {
    private static let address: String? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID") else { return nil }
        return "0x" + String(UInt(bitPattern: symbol), radix: 16)
    }()

    enum Answer: Sendable, Equatable { case headless, client, inconclusive }

    private static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight"

    /// vmmap's line for the address: "unused" twice when the library is not loaded, neither when it is.
    static func answer(_ output: String) -> Answer {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("--->") }) else { return .inconclusive }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.last == skyLight[...], fields.count > 3 else { return .inconclusive }
        let unused = (fields[1] == "unused", fields[fields.count - 2] == "unused")
        if unused == (true, true), fields[2] == "__TEXT" { return .headless }
        return unused == (false, false) && fields[1] == "__TEXT" ? .client : .inconclusive
    }

    /// `tool` and `limit` are vmmap and one second outside the tests.
    static func probe(_ pid: Int32, tool: String = "/usr/bin/vmmap", limit: Double = 1) -> Answer {
        guard let address else { return .inconclusive }
        let vmmap = Process(), output = Pipe()
        vmmap.executableURL = URL(fileURLWithPath: tool)
        vmmap.arguments = ["-wide", String(pid), address]
        vmmap.standardOutput = output
        vmmap.standardError = FileHandle.nullDevice
        // At one address vmmap prints three region descriptions. Bound the wait under memory pressure.
        let done = DispatchSemaphore(value: 0)
        vmmap.terminationHandler = { _ in done.signal() }
        do { try vmmap.run() } catch { return .inconclusive }
        guard done.wait(timeout: .now() + limit) == .success else {
            if vmmap.isRunning { vmmap.terminate() }
            return .inconclusive
        }
        guard vmmap.terminationStatus == 0, let data = try? output.fileHandleForReading.readToEnd() else { return .inconclusive }
        return answer(String(decoding: data, as: UTF8.self))
    }
}
