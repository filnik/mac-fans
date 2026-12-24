import AppKit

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

    @MainActor static var cachedCount: Int { cache.count }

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

    /// From the bundle or, where opening it would make macOS ask the user, what Launch Services knows of the running app.
    static func app(
        _ process: ProcessEntry, canRead: (String) -> Bool = { PrivatePlaces.canRead($0) }, running: (String) -> App? = running
    ) -> App? {
        guard process.isApp, let path = process.bundlePath else { return nil }
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard canRead(path) else { return running(path) ?? App(name: file) }
        guard let bundle = Bundle(path: path) else { return nil }
        let info = bundle.infoDictionary ?? [:]
        let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
        return App(name: name ?? file, version: info["CFBundleShortVersionString"] as? String, identifier: bundle.bundleIdentifier)
    }

    /// Looked up by the bundle's place, never by pid, which another program can have by now. None of this opens the bundle.
    static func running(_ bundle: String) -> App? {
        let app = NSWorkspace.shared.runningApplications.first { $0.bundleURL.map { PrivatePlaces.isSame($0.path, bundle) } == true }
        return app.flatMap { app in app.localizedName.map { App(name: $0, identifier: app.bundleIdentifier) } }
    }

    /// Only for the user's own processes: the kernel refuses other users'.
    static func arguments(of pid: Int32) -> [String]? { argv(of: pid).map { Array($0.dropFirst()) } }

    static func argv(of pid: Int32) -> [String]? { ProcessArguments.argv(of: pid) }
    static func arguments(procargs buffer: [UInt8]) -> [String]? { ProcessArguments.argv(procargs: buffer).map { Array($0.dropFirst()) } }
}
