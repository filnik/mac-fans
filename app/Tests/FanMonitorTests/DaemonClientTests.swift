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
        guard bound == 0, listen(listener, 8) == 0 else {
            let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(listener)
            if bound == 0 { unlink(path) }
            throw failure
        }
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
                // A client that gave up has hung up: the write must fail, not end the test process.
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                if let answer = reply(request) {
                    let out = Array((answer + "\n").utf8)
                    if let drip {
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

    /// The socket file goes now, not when the thread gets to it: the test process may end first.
    deinit {
        stop.set()
        FakeDaemon.knock(path)  // wakes the accept, so the thread sees the flag
        unlink(path)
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
        #expect(DaemonClient.profile(.ac, .apple) == "profile ac apple")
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

/// One connection on a private socket, served by `serve` on its own thread; nil never accepts it.
final class SlowPeer: @unchecked Sendable {
    let path: String
    private let listener: Int32
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var received: [String] = []
    private var closed: ContinuousClock.Instant?

    var lines: [String] { lock.withLock { received } }
    /// When the client closed its end while the peer still owed it a reply; nil when it did not.
    var closedAt: ContinuousClock.Instant? { lock.withLock { closed } }

    /// `path`: a test of the peer's own failure gives one that cannot be bound.
    init(path: String = NSTemporaryDirectory() + "fc-\(UUID().uuidString.prefix(8)).sock", _ serve: (@Sendable (SlowPeer, Int32) -> Void)?) throws {
        self.path = path
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 1) == 0 else {
            let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(listener)
            if bound == 0 { unlink(path) }
            // deinit still runs after this throw: with no thread to signal `done`, finish() must not wait for it.
            finished = true
            throw failure
        }
        guard let serve else {
            done.signal()
            return
        }
        Thread.detachNewThread { [self] in
            defer { done.signal() }
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 3000) > 0 else { return }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            serve(self, fd)
            close(fd)
        }
    }

    private var finished = false

    /// Waits for the thread, so the socket is not closed under it. Once; a test that throws before it calls it gets it
    /// from `deinit`, after the thread let go of the peer.
    func finish() {
        guard !lock.withLock({ () -> Bool in defer { finished = true }; return finished }) else { return }
        done.wait()
        close(listener)
        unlink(path)
    }

    deinit { finish() }

    func readLine(_ fd: Int32) -> Bool {
        var bytes = [UInt8](), byte: UInt8 = 0
        while bytes.count < 256, read(fd, &byte, 1) == 1 {
            if byte == 10 {
                lock.withLock { received.append(String(decoding: bytes, as: UTF8.self)) }
                return true
            }
            bytes.append(byte)
        }
        return false
    }

    /// Waits, up to `seconds`, for the client to close its end without sending anything more.
    func waitForClose(_ fd: Int32, upTo seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0), byte: UInt8 = 0
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        if read(fd, &byte, 1) == 0 { lock.withLock { closed = .now } }
    }

    func send(_ fd: Int32, _ line: String, after seconds: TimeInterval = 0) {
        Thread.sleep(forTimeInterval: seconds)
        _ = Array((line + "\n").utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}

/// The one time limit of an exchange, against peers that are slow at each step.
struct DaemonDeadlineTests {
    private func failure(_ peer: SlowPeer, line: String = "auto", limit: Duration) -> (DaemonClient.Failure?, Duration) {
        let start = ContinuousClock.now
        var failure: DaemonClient.Failure?
        do { _ = try DaemonClient.exchange(path: peer.path, line: line, limit: limit) } catch { failure = error as? DaemonClient.Failure }
        let took = ContinuousClock.now - start
        peer.finish()
        return (failure, took)
    }

    @Test func `a reply that comes after the time limit is not accepted`() throws {
        let peer = try SlowPeer { peer, fd in
            if peer.readLine(fd) { peer.send(fd, "ok", after: 1.5) }
        }
        let (failure, took) = failure(peer, limit: .milliseconds(250))
        // Waiting for the reply would take 1.5 s.
        #expect(failure == .lateReply && took < .milliseconds(1200))
        #expect(peer.lines == ["auto"])
    }

    @Test func `the challenge and the final reply share the one time limit`() throws {
        // Each step is within the limit by itself; the final reply comes 0.9 s after the start.
        let peer = try SlowPeer { peer, fd in
            guard peer.readLine(fd) else { return }
            peer.send(fd, "challenge 0123456789abcdef", after: 0.1)
            if peer.readLine(fd) { peer.send(fd, "ok", after: 0.8) }
        }
        let (failure, took) = failure(peer, limit: .milliseconds(600))
        // The kind proves it: one limit per step would take the reply at 0.9 s. The time only bounds a hang.
        #expect(failure == .lateReply && took < .milliseconds(1500))
        #expect(peer.lines == ["auto", "response 0123456789abcdef"])
    }

    @Test func `a challenge answered in time still gets the final reply`() throws {
        let peer = try SlowPeer { peer, fd in
            guard peer.readLine(fd) else { return }
            peer.send(fd, "challenge 0123456789abcdef", after: 0.05)
            if peer.readLine(fd) { peer.send(fd, "error permission denied", after: 0.05) }
        }
        let reply = try DaemonClient.exchange(path: peer.path, line: "auto", limit: .seconds(2))
        peer.finish()
        #expect(reply == "error permission denied" && peer.lines == ["auto", "response 0123456789abcdef"])
    }

    @Test func `a request that cannot be written in time was never delivered`() throws {
        // Nobody accepts or reads: the line is larger than what the socket holds.
        let peer = try SlowPeer(nil)
        let (failure, took) = failure(peer, line: String(repeating: "x", count: 4 << 20), limit: .milliseconds(250))
        // Nobody ever reads it: a write that is not bounded never returns.
        #expect(failure == .notDelivered && took < .milliseconds(2000))
    }

    @Test func `a peer that cannot bind its socket throws and its deinit does not wait for a thread`() {
        let returned = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = try? SlowPeer(path: "/nonexistent-\(UUID().uuidString.prefix(8))/fc.sock") { _, _ in }
            returned.signal()
        }
        #expect(returned.wait(timeout: .now() + 5) == .success)
    }

    @Test func `nobody listening is told from a peer that is slow`() throws {
        let start = ContinuousClock.now
        #expect(throws: DaemonClient.Failure.unavailable) {
            try DaemonClient.exchange(path: NSTemporaryDirectory() + "fc-nobody.sock", line: "auto", limit: .seconds(5))
        }
        // At once, not after the limit as for a slow peer.
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    /// fancurve's times and the client's limits shrunk alike: the slowest command takes 2.4 s and its limit is 2.6 s.
    /// The 0.5 s fancurve gets over its slowest becomes 200 ms: room for a loaded CI runner to wake a thread late. At a
    /// twentieth (25 ms) the tests failed there.
    private static let scale = 0.4

    /// A healthy fancurve as PROTOCOL.md has it: a challenge within the request's stage, the reply at `at`. Its times
    /// count from before the client starts, not from when the peer thread gets to run: a late thread is not a slow fancurve.
    private func slow(_ line: String, replyAt at: Double) async throws -> (reply: String?, failure: DaemonClient.Failure?, took: Duration, lines: [String]) {
        let scale = Self.scale, begun = Date()
        let peer = try SlowPeer { peer, fd in
            guard peer.readLine(fd) else { return }
            if line != "procs" {
                Thread.sleep(until: begun + (0.75 * DaemonClient.Slowest.stage) * scale)
                peer.send(fd, "challenge 0123456789abcdef", after: 0)
                guard peer.readLine(fd) else { return }
            }
            Thread.sleep(until: begun + at)
            peer.send(fd, line == "procs" ? "{}" : "ok", after: 0)
        }
        let start = ContinuousClock.now
        var reply: String?, failure: DaemonClient.Failure?
        do { reply = try await DaemonClient(path: peer.path, scale: scale).send(line) } catch { failure = error as? DaemonClient.Failure }
        let took = ContinuousClock.now - start
        peer.finish()
        return (reply, failure, took, peer.lines)
    }

    /// A fancurve that replies only after the client has closed the connection, so the client gives up by the order of
    /// events and not by timing. `hang` only bounds a client that keeps waiting: then the reply comes after it.
    private static let hang = 10

    /// `gaveUp`: when the client closed, by the peer's thread. The test itself goes on only when Swift's pool has a thread.
    private func late(_ line: String) async throws -> (reply: String?, failure: DaemonClient.Failure?, gaveUp: Duration?, lines: [String]) {
        let peer = try SlowPeer { peer, fd in
            guard peer.readLine(fd) else { return }
            if line != "procs" {
                peer.send(fd, "challenge 0123456789abcdef", after: 0)
                guard peer.readLine(fd) else { return }
            }
            peer.waitForClose(fd, upTo: Self.hang)
            peer.send(fd, line == "procs" ? "{}" : "ok", after: 0)
        }
        let start = ContinuousClock.now
        var reply: String?, failure: DaemonClient.Failure?
        do { reply = try await DaemonClient(path: peer.path, scale: Self.scale).send(line) } catch { failure = error as? DaemonClient.Failure }
        peer.finish()
        return (reply, failure, peer.closedAt.map { $0 - start }, peer.lines)
    }

    @Test func `a command answered just inside the slowest fancurve gets its reply`() async throws {
        let slowest = DaemonClient.Slowest.change * Self.scale
        let got = try await slow("auto", replyAt: slowest - 0.01)
        #expect(got.reply == "ok" && got.failure == nil && got.took > .seconds(slowest - 0.04))
        #expect(got.lines == ["auto", "response 0123456789abcdef"])
    }

    @Test func `a command answered past its time limit is late`() async throws {
        let limit = DaemonClient.limit(for: "auto", scale: Self.scale)
        let got = try await late("auto")
        let seen: Comment = "reply \(got.reply ?? "none"), failure \(String(describing: got.failure)), gave up after \(String(describing: got.gaveUp))"
        #expect(got.reply == nil && got.failure == .lateReply, seen)
        // Not before its limit; and well before `hang`, after which a client that kept waiting would get the reply.
        let gaveUp = try #require(got.gaveUp, seen)
        #expect(gaveUp >= limit && gaveUp < .seconds(Self.hang - 3), seen)
        #expect(got.lines == ["auto", "response 0123456789abcdef"])
    }

    @Test func `a read answered just inside the slowest fancurve gets its reply`() async throws {
        let slowest = DaemonClient.Slowest.read * Self.scale
        let got = try await slow("procs", replyAt: slowest - 0.01)
        #expect(got.reply == "{}" && got.failure == nil && got.took > .seconds(slowest - 0.04))
        #expect(got.lines == ["procs"])
    }

    @Test func `a read answered past its time limit is late`() async throws {
        let limit = DaemonClient.limit(for: "procs", scale: Self.scale)
        let got = try await late("procs")
        let seen: Comment = "reply \(got.reply ?? "none"), failure \(String(describing: got.failure)), gave up after \(String(describing: got.gaveUp))"
        #expect(got.reply == nil && got.failure == .lateReply, seen)
        // Not before its limit; and well before `hang`, after which a client that kept waiting would get the reply.
        let gaveUp = try #require(got.gaveUp, seen)
        #expect(gaveUp >= limit && gaveUp < .seconds(Self.hang - 3), seen)
        #expect(got.lines == ["procs"])
    }

    @Test func `the time limits in the app are the ones PROTOCOL gives for the slowest fancurve`() {
        // 2 s a stage: two for a read, three for a command.
        #expect(DaemonClient.Slowest.stage == 2)
        #expect(DaemonClient.Slowest.read == 4 && DaemonClient.Slowest.change == 6)
        #expect(DaemonClient.limit(for: "procs") == .seconds(4.5) && DaemonClient.limit(for: "auto") == .seconds(6.5))
        #expect(DaemonClient.limit(for: DaemonClient.energyMode(.ac, 2)) == .seconds(6.5))
        #expect(DaemonClient().limit == nil && DaemonClient().scale == 1)
    }
}
