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
    @MainActor
    static func quit(_ process: ProcessEntry, force: Bool) {
        guard canQuit(uid: process.uid, pid: process.pid) else { return }
        if let app = NSRunningApplication(processIdentifier: process.pid), force ? app.forceTerminate() : app.terminate() { return }
        kill(process.pid, force ? SIGKILL : SIGTERM)
    }

    static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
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

    var title: String {
        switch kind {
        case .confirm: "Quit \(process.label)?"
        case .force: "Force quit \(process.label)?"
        case .stuck: "\(process.label) is still running"
        }
    }

    var message: String {
        switch kind {
        case .confirm where process.isApp:
            "\(process.name) quits as it would with ⌘Q and may ask you to save. Force Quit stops it at once and loses unsaved work."
        case .confirm: "Quit asks it to stop cleanly. Force Quit stops it at once. Either way, unsaved work in it may be lost."
        case .force: "It stops at once, with no chance to save. Unsaved work in it is lost."
        case .stuck: "It hasn’t stopped since you chose Quit. Force Quit stops it at once, and unsaved work in it is lost."
        }
    }

    var buttons: [Button] {
        switch kind {
        case .confirm:
            [Button(title: "Quit", style: .primary, action: .quit), Button(title: "Force Quit", style: .destructive, action: .forceQuit),
             Button(title: "Cancel", style: .plain, action: .cancel)]
        case .force: [Button(title: "Force Quit", style: .primary, action: .forceQuit), Button(title: "Cancel", style: .plain, action: .cancel)]
        case .stuck: [Button(title: "Force Quit", style: .primary, action: .forceQuit), Button(title: "Keep Waiting", style: .plain, action: .cancel)]
        }
    }
}
