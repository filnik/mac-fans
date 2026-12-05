import Foundation
import Testing
@testable import FanMonitor

/// A Unix socket server that answers each connection's one line the way fancurve does.
final class FakeDaemon: @unchecked Sendable {
    let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var received: [String] = []
    private let stop = StopFlag()

    var requests: [String] { lock.withLock { received } }

    /// `reply` returns the line to answer with; nil closes the connection without a word. With `drip` the line goes
    /// out one byte at a time, `drip` seconds apart, until the client hangs up.
    init(drip: TimeInterval? = nil, reply: @escaping @Sendable (String) -> String?) throws {
        path = NSTemporaryDirectory() + "fc-\(UUID().uuidString.prefix(8)).sock"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        precondition(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // The thread owns the listener and closes it itself once stopped: closed from deinit while the thread still
        // waits in accept, its number could go to the next test's listener, and this thread would take that test's
        // first connection.
        Thread.detachNewThread { [weak self, listener, stop, path] in
            while true {
                let fd = accept(listener, nil, nil)
                if stop.isSet || fd < 0 {
                    if fd >= 0 { close(fd) }
                    close(listener)
                    unlink(path)
                    return
                }
                var line = [UInt8]()
                var byte: UInt8 = 0
                while line.count < 256, read(fd, &byte, 1) == 1, byte != 10 { line.append(byte) }
                let request = String(decoding: line, as: UTF8.self)
                self?.lock.withLock { self?.received.append(request) }
                if let answer = reply(request) {
                    let out = Array((answer + "\n").utf8)
                    if let drip {
                        var on: Int32 = 1
                        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                        for var byte in out {
                            Thread.sleep(forTimeInterval: drip)
                            guard write(fd, &byte, 1) == 1 else { break }
                        }
                    } else {
                        _ = out.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                    }
                }
                close(fd)
            }
        }
    }

    deinit {
        stop.set()
        FakeDaemon.knock(path)  // wakes the accept, so the thread sees the flag
    }

    private static func knock(_ path: String) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(fd)
    }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

struct DaemonClientTests {
    @Test func `the commands are the lines of the protocol`() {
        #expect(DaemonClient.profile(.ac, .lowPower) == "profile ac low-power")
        #expect(DaemonClient.profile(.battery, .aggressive) == "profile battery aggressive")
        #expect(DaemonClient.manual(percent: 60, duration: .hour) == "manual 60 3600")
        #expect(DaemonClient.manual(percent: 140, duration: .untilSwitchBack) == "manual 100 0")
        #expect(DaemonClient.auto == "auto")
        #expect(DaemonClient.keepAwake(false) == "keep-awake off")
    }

    @Test func `sends one line per connection and takes ok`() async throws {
        let daemon = try FakeDaemon { _ in "ok" }
        let client = DaemonClient(path: daemon.path)
        try await client.command(DaemonClient.manual(percent: 45, duration: .fifteenMinutes))
        try await client.command(DaemonClient.auto)
        #expect(daemon.requests == ["manual 45 900", "auto"])
    }

    @Test func `an error reply carries its reason`() async throws {
        let daemon = try FakeDaemon { _ in "error not allowed" }
        await #expect(throws: DaemonClient.Failure.refused("not allowed")) {
            try await DaemonClient(path: daemon.path).command("auto")
        }
    }

    @Test func `no socket and a silent daemon both fail without hanging`() async throws {
        await #expect(throws: DaemonClient.Failure.unavailable) {
            try await DaemonClient(path: NSTemporaryDirectory() + "fc-missing.sock").command("auto")
        }
        let daemon = try FakeDaemon { _ in nil }
        await #expect(throws: DaemonClient.Failure.badReply) { try await DaemonClient(path: daemon.path).command("auto") }
        await #expect(throws: DaemonClient.Failure.unavailable) {
            try await DaemonClient(path: String(repeating: "x", count: 200)).command("auto")
        }
    }

    @Test func `procs parses the reply of the protocol`() async throws {
        let json = #"{"updated": 1796209975.7, "interval": 5.0, "total_watts": 26.4, "processes": [{"pid": 812, "uid": 501, "name": "java", "path": "/Library/Java/bin/java", "hint": "Gradle daemon", "watts": 9.6, "cpu": 612.0, "memory": 4187593113}, {"pid": 90, "uid": 0, "name": "WindowServer", "path": "/System/Library/WindowServer", "hint": "", "watts": 0.9, "cpu": 24.1, "memory": 429916160}]}"#
        let daemon = try FakeDaemon { $0 == "procs" ? json : "error unknown" }
        let snapshot = try await DaemonClient(path: daemon.path).processes()
        #expect(snapshot.totalWatts == 26.4)
        #expect(snapshot.processes.map(\.pid) == [812, 90])
        #expect(snapshot.processes[0].label == "java (Gradle daemon)")
        #expect(snapshot.processes[0].memory == 4_187_593_113)
        #expect(snapshot.processes[1].caption == "Draws the screen")
        #expect(!snapshot.processes[0].isApp)
    }

    @Test func `before the second sample the daemon is still measuring`() async throws {
        let daemon = try FakeDaemon { _ in #"{"updated":0,"interval":0,"total_watts":0,"processes":[]}"# }
        #expect(try await DaemonClient(path: daemon.path).processes().isMeasuring)
        #expect(!ProcessSnapshot(updated: 5, interval: 5, totalWatts: 0, processes: []).isMeasuring)
    }

    @Test func `a reply that is not the processes is a bad reply`() async throws {
        let daemon = try FakeDaemon { _ in "error unknown request" }
        await #expect(throws: DaemonClient.Failure.badReply) { _ = try await DaemonClient(path: daemon.path).processes() }
    }

    @Test func `the socket path can be overridden`() {
        setenv("FANCURVE_SOCKET", "/tmp/x.sock", 1)
        defer { unsetenv("FANCURVE_SOCKET") }
        #expect(DaemonClient().path == "/tmp/x.sock")
    }

    @Test func `an app is told from a tool by its path`() {
        func entry(_ path: String) -> ProcessEntry {
            ProcessEntry(pid: 10, uid: 501, name: "x", path: path, hint: "", watts: 1, cpu: 1, memory: 1)
        }
        #expect(entry("/Applications/Xcode.app/Contents/MacOS/Xcode").isApp)
        #expect(entry("/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper").bundlePath == "/Applications/Google Chrome.app")
        #expect(!entry("/usr/bin/clang").isApp)
    }
}
