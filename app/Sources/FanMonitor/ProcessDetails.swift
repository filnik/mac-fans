import Foundation

/// What the details pane adds to a process of the list, read once when its row is selected.
struct ProcessDetails: Sendable, Equatable {
    struct App: Sendable, Equatable {
        var name: String
        var version: String?
        var identifier: String?
    }

    var user: String?
    var started: Date?
    var parentPid: Int32?
    var parentName: String?
    /// The arguments after the program, for the user's own processes only.
    var arguments: [String]?
    var app: App?

    private struct Key: Hashable {
        var pid: Int32
        var seconds: Int
        var microseconds: Int32
    }

    @MainActor private static var cache: [Key: ProcessDetails] = [:]

    /// Kept per pid and start time. A pid that no longer holds the listed process gets only the user and the app.
    @MainActor static func of(_ process: ProcessEntry) -> ProcessDetails {
        var details = ProcessDetails(user: userName(process.uid), app: app(process))
        guard let info = kernelInfo(process.pid), info.kp_eproc.e_ucred.cr_uid == process.uid else { return details }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        guard started <= process.sampled + 1 else { return details }
        let key = Key(pid: process.pid, seconds: start.tv_sec, microseconds: start.tv_usec)
        if let cached = cache[key] { return cached }
        details.started = Date(timeIntervalSince1970: started)
        let parent = info.kp_eproc.e_ppid
        if parent != process.pid {
            details.parentPid = parent
            details.parentName = name(of: parent)
        }
        if process.uid == getuid() { details.arguments = arguments(of: process.pid) }
        if cache.count >= 64 { cache.removeAll() }
        cache[key] = details
        return details
    }

    /// Works for every process without root; nil when there is no such pid.
    static func kernelInfo(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid >= 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride else { return nil }
        return info
    }

    /// The kernel's name, and "Claude Code 2.1.334" for Claude Code as the daemon names it.
    static func name(of pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let length = Int(proc_name(pid, &buffer, UInt32(buffer.count)))
        var name = String(decoding: buffer.prefix(max(0, length)), as: UTF8.self)
        if name.isEmpty, let info = kernelInfo(pid) {
            name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        guard !name.isEmpty else { return nil }
        guard name.first?.isNumber == true else { return name }
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        let claude = String(decoding: path.prefix(max(0, count)), as: UTF8.self).hasSuffix("/.local/share/claude/versions/" + name)
        return claude ? "Claude Code " + name : name
    }

    static func userName(_ uid: UInt32) -> String? {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        return buffer.withUnsafeMutableBufferPointer { buffer in
            guard getpwuid_r(uid, &entry, buffer.baseAddress, buffer.count, &result) == 0, result != nil, let name = entry.pw_name else { return nil }
            return String(cString: name)
        }
    }

    static func app(_ process: ProcessEntry) -> App? {
        guard process.isApp, let path = process.bundlePath, let bundle = Bundle(path: path) else { return nil }
        let info = bundle.infoDictionary ?? [:]
        let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
        return App(
            name: name ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
            version: info["CFBundleShortVersionString"] as? String, identifier: bundle.bundleIdentifier)
    }

    /// Only for the user's own processes: the kernel refuses other users'.
    static func arguments(of pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return arguments(procargs: Array(buffer.prefix(size)))
    }

    /// A KERN_PROCARGS2 buffer holds argc, the executable's path, NUL padding, argv, then the environment.
    static func arguments(procargs buffer: [UInt8]) -> [String]? {
        guard buffer.count > 4 else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc > 0 else { return nil }
        var index = buffer[4...].firstIndex(of: 0) ?? buffer.count
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var argv: [String] = []
        while argv.count < argc, index < buffer.count {
            let end = buffer[index...].firstIndex(of: 0) ?? buffer.count
            argv.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return Array(argv.dropFirst())
    }
}
