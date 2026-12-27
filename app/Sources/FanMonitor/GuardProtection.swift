import AppKit
import os

enum GuardProtection {
    /// What the live checks say about stopping a process that is over the memory limit.
    enum Answer: Sendable, Equatable {
        case stoppable
        /// Shown to be one the guard never stops: an app, an agent, a system process, a WindowServer client.
        case protected
        /// The WindowServer check gave no answer this time: no stop now, and no lasting protection either.
        case inconclusive
    }

    /// Launch Services and the window list are other processes: asked with a limit.
    static let services = BoundedQuestion()

    /// Called only for a verdict over the memory limit, including once more after SIGSTOP: with the process frozen,
    /// nothing here may wait without a limit.
    static func check(
        _ process: GuardProcess, windowServer: (Int32) -> WindowServerClient.Answer = { WindowServerClient.probe($0) }
    ) -> Answer {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_flags & UInt32(PROC_FLAG_SYSTEM) == 0, info.pbi_uid == process.uid, info.pbi_ruid == process.uid, info.pbi_svuid == process.uid,
              GuardSampler.path(of: process.pid) == process.path,
              !process.hasProtectedPath, !process.scriptAgent,
              !GuardSampler.isScriptAgent(path: process.path, argv: ProcessArguments.argv(of: process.pid), protectingTarget: true)
        else { return .protected }
        let pid = process.pid
        guard let isApp = services.ask(limit: 1, { NSRunningApplication(processIdentifier: pid) != nil }) else { return .inconclusive }
        guard !isApp else { return .protected }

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

/// Asks a system service on another thread and waits for `limit` seconds at most. One question at a time: a service
/// that hangs holds one thread, and until it answers the next questions get no answer (nil) either.
final class BoundedQuestion: Sendable {
    private let turn = DispatchSemaphore(value: 1)
    /// Not a global queue: that one gives no thread while blocked calls hold one per core, and the limit runs out.
    private let queue = DispatchQueue(label: "dev.neednerd.fanmonitor.question", qos: .userInitiated)

    func ask<Value: Sendable>(limit: Double, _ question: @escaping @Sendable () -> Value) -> Value? {
        let deadline = DispatchTime.now() + limit
        guard turn.wait(timeout: deadline) == .success else { return nil }
        let answer = OSAllocatedUnfairLock<Value?>(initialState: nil), done = DispatchSemaphore(value: 0)
        queue.async { [turn] in
            let value = question()
            answer.withLock { $0 = value }
            turn.signal()
            done.signal()
        }
        return done.wait(timeout: deadline) == .success ? answer.withLock { $0 } : nil
    }
}

/// A process with windows may never register with Launch Services, so NSRunningApplication alone can miss it. Here a
/// client is one that has loaded AppKit, as every usual toolkit does, or that owns a window, on screen or not.
/// SkyLight, WindowServer's own library, no longer tells them apart: on macOS 27.3 (measured on 24 Dec 2026) every
/// program that links CoreFoundation has it loaded, git, node and Python included.
/// Not covered: a Quartz client with no AppKit and no window, such as a tool that only reads the displays.
/// vmmap reads dyld's image list, including for system binaries. Inspect just the one shared-cache address.
/// A different cache (e.g. Rosetta), an inaccessible process or an unfamiliar answer does not authorize a stop.
enum WindowServerClient {
    private static let address: String? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "NSApplicationLoad") else { return nil }
        return "0x" + String(UInt(bitPattern: symbol), radix: 16)
    }()

    enum Answer: Sendable, Equatable { case headless, client, inconclusive }

    private static let appKit = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"

    /// vmmap's line for the address: "unused" twice when the library is not loaded, neither when it is.
    static func answer(_ output: String) -> Answer {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("--->") }) else { return .inconclusive }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.last == appKit[...], fields.count > 3 else { return .inconclusive }
        let unused = (fields[1] == "unused", fields[fields.count - 2] == "unused")
        if unused == (true, true), fields[2] == "__TEXT" { return .headless }
        return unused == (false, false) && fields[1] == "__TEXT" ? .client : .inconclusive
    }

    /// `tool` and `limit` are vmmap and one second outside the tests; the limit counts for each of the two questions.
    static func probe(_ pid: Int32, tool: String = "/usr/bin/vmmap", limit: Double = 1) -> Answer {
        let loaded = appKit(in: pid, tool: tool, limit: limit)
        return loaded == .headless ? windows(of: pid, limit: limit) : loaded
    }

    /// `owners` is the window list outside the tests.
    static func windows(of pid: Int32, limit: Double = 1, owners: @escaping @Sendable () -> Set<Int32>? = { windowOwners() }) -> Answer {
        guard let owners = GuardProtection.services.ask(limit: limit, owners).flatMap({ $0 }) else { return .inconclusive }
        return owners.contains(pid) ? .client : .headless
    }

    /// The owners of the session's windows, on screen or not; nil when the list cannot be read in full. It needs no
    /// Screen Recording permission and never asks for it (WWDC 2019, session 701): that is only for window names.
    static func windowOwners() -> Set<Int32>? {
        guard let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[CFString: Any]], !list.isEmpty else { return nil }
        let owners = list.compactMap { $0[kCGWindowOwnerPID] as? Int32 }
        return owners.count == list.count ? Set(owners) : nil
    }

    private static func appKit(in pid: Int32, tool: String, limit: Double) -> Answer {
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
