import AppKit

/// Quitting runs in the app with the user's own rights; nothing goes through the daemon.
enum ProcessQuit {
    /// How long Quit gets before the app offers Force Quit.
    static let grace: Duration = .seconds(5)

    /// Only the user's own processes; never launchd, the kernel or this app.
    static func canQuit(uid: UInt32, pid: Int32, me: UInt32 = getuid(), myPid: Int32 = getpid()) -> Bool {
        uid == me && pid > 1 && pid != myPid
    }

    /// Apps quit as with ⌘Q (or forceTerminate); everything else gets SIGTERM (or SIGKILL).
    /// Does nothing, and says so, unless `pid` is still the process the user was asked about.
    @MainActor @discardableResult
    static func quit(
        _ process: ProcessEntry, identity: ProcessIdentity, force: Bool, lookup: ProcessIdentity.Lookup = ProcessIdentity.current
    ) -> Bool {
        guard canQuit(uid: process.uid, pid: process.pid), identity.isStillAt(process.pid, lookup: lookup) else { return false }
        if let app = NSRunningApplication(processIdentifier: process.pid), force ? app.forceTerminate() : app.terminate() { return true }
        guard identity.isStillAt(process.pid, lookup: lookup) else { return false }
        kill(process.pid, force ? SIGKILL : SIGTERM)
        return true
    }

    static func isAlive(_ identity: ProcessIdentity, pid: Int32, lookup: ProcessIdentity.Lookup = ProcessIdentity.current) -> Bool {
        identity.isStillAt(pid, lookup: lookup)
    }
}

/// Who a pid was when the user opened the dialog: a pid can be reused once its process has gone.
struct ProcessIdentity: Sendable, Equatable {
    typealias Lookup = @Sendable (Int32) -> ProcessIdentity?

    var startSeconds: Int64
    var startMicroseconds: Int64
    var uid: UInt32
    var name: String

    /// From the kernel; nil when there is no such process.
    static func current(_ pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let name = text(info.pbi_name)
        return ProcessIdentity(
            startSeconds: Int64(info.pbi_start_tvsec), startMicroseconds: Int64(info.pbi_start_tvusec), uid: info.pbi_uid,
            name: name.isEmpty ? text(info.pbi_comm) : name)
    }

    /// The identity of the process the list shows, nil when it is gone or its pid already belongs to someone else:
    /// another user, another name, or a process that started after the sample the list comes from (`updated` has one
    /// decimal).
    static func capture(of process: ProcessEntry, lookup: Lookup = ProcessIdentity.current) -> ProcessIdentity? {
        lookup(process.pid).flatMap {
            $0.uid == process.uid && $0.started <= process.sampled + 1 && $0.isListed(as: process.name) ? $0 : nil
        }
    }

    /// Whether fancurve's list calls this process `listed`: the kernel's name cut at 32 bytes, as `proc_name` gives
    /// it, alone or after "Claude Code ". A character cut in half there reads "?" in the list: the name counts up to it.
    func isListed(as listed: String) -> Bool {
        let limit = 2 * Int(MAXCOMLEN), whole = name.prefix { $0 != "\u{FFFD}" }
        return [String(whole), "Claude Code " + whole].contains { mine in
            let cut = mine.utf8.prefix(limit)
            return whole.count == name.count ? listed.utf8.prefix(limit).elementsEqual(cut) : listed.utf8.starts(with: cut)
        }
    }

    var started: Double { Double(startSeconds) + Double(startMicroseconds) / 1_000_000 }

    func isStillAt(_ pid: Int32, lookup: Lookup = ProcessIdentity.current) -> Bool { lookup(pid) == self }
}

/// The dialog over the Processes tab.
struct QuitSheet: Sendable, Equatable {
    enum Kind: Sendable { case confirm, force, stuck }
    enum Action: Sendable { case quit, forceQuit, cancel }
    struct Button: Sendable, Equatable {
        enum Style: Sendable { case primary, destructive, plain }
        var title: String
        var style: Style
        var action: Action
    }

    var kind: Kind
    var process: ProcessEntry
    /// Who the process was when the dialog opened; nil means it is gone and nothing may be sent.
    var identity: ProcessIdentity?

    var title: String {
        switch kind {
        case .confirm: String(localized: "Quit \(process.label)?")
        case .force: String(localized: "Force quit \(process.label)?")
        case .stuck: String(localized: "\(process.label) is still running")
        }
    }

    var message: String {
        switch kind {
        case .confirm where process.isApp:
            String(localized: "\(process.name) quits as it would with ⌘Q and may ask you to save. Force Quit stops it at once and loses unsaved work.")
        case .confirm: String(localized: "Quit asks it to stop cleanly. Force Quit stops it at once. Either way, unsaved work in it may be lost.")
        case .force: String(localized: "It stops at once, with no chance to save. Unsaved work in it is lost.")
        case .stuck: String(localized: "It hasn’t stopped since you chose Quit. Force Quit stops it at once, and unsaved work in it is lost.")
        }
    }

    private var quit: String { String(localized: "Quit", comment: "Button: quit the app or a process") }
    private var forceQuit: String { String(localized: "Force Quit") }
    private var cancel: String { String(localized: "Cancel") }

    var buttons: [Button] {
        switch kind {
        case .confirm:
            [Button(title: quit, style: .primary, action: .quit), Button(title: forceQuit, style: .destructive, action: .forceQuit),
             Button(title: cancel, style: .plain, action: .cancel)]
        case .force: [Button(title: forceQuit, style: .primary, action: .forceQuit), Button(title: cancel, style: .plain, action: .cancel)]
        case .stuck:
            [Button(title: forceQuit, style: .primary, action: .forceQuit),
             Button(title: String(localized: "Keep Waiting"), style: .plain, action: .cancel)]
        }
    }
}
