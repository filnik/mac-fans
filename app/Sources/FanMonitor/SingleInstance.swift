import Foundation

/// One Fan Monitor at a time: a copy in /Applications and a build from app/dist share the bundle id, and each would
/// add its own menu bar item. The copy that started first stays; a later one hands over to it and quits.
enum SingleInstance {
    /// Passed to the copy a language change starts: it replaces the running one, which quits once it is up.
    static let replacingArgument = "--replaces-running-copy"
    /// A reopen this soon after launch is a second login item, not the user: the panel stays closed.
    static let reopenQuiet: Duration = .seconds(10)

    static func reopenShowsPanel(since launch: Duration) -> Bool { launch >= reopenQuiet }

    struct Copy: Equatable, Sendable {
        var pid: pid_t
        var bundleID: String?
        var launched: Date?
    }

    /// The running copy this one should give way to, if any: same bundle id, another pid, and started earlier.
    /// Two copies that start together both look: the later launch date, or the higher pid on a tie, is the one that quits.
    /// The same order for every copy, so two copies never both give way. A missing date sorts first: at worst both stay.
    static func earlier(than own: Copy, among running: [Copy]) -> Copy? {
        guard let bundleID = own.bundleID else { return nil }
        func key(_ copy: Copy) -> (Date, pid_t) { (copy.launched ?? .distantPast, copy.pid) }
        return running
            .filter { $0.pid != own.pid && $0.bundleID == bundleID && key($0) < key(own) }
            .min { key($0) < key($1) }
    }

    /// When the kernel started `pid`: Launch Services has no launch date for a binary started by hand.
    static func startTime(of pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
