import Foundation

/// One process of the daemon's `procs` reply.
struct ProcessEntry: Decodable, Sendable, Equatable, Identifiable {
    var pid: Int32
    var uid: UInt32
    var name: String
    var path: String?
    var hint: String?
    var watts: Double
    var cpu: Double
    var memory: Double
    /// The `updated` of the reply this entry comes from: Quit refuses a pid whose process started after it.
    var sampled = 0.0

    private enum CodingKeys: String, CodingKey { case pid, uid, name, path, hint, watts, cpu, memory }

    var id: Int32 { pid }
    var isApp: Bool { path?.contains(".app/Contents/MacOS/") == true && bundlePath != nil }
    /// The outermost .app the executable lives in.
    var bundlePath: String? {
        guard let path, let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }
    /// "java (Gradle daemon)" when the daemon tells two processes of the same name apart.
    var label: String { (hint ?? "").isEmpty ? name : "\(name) (\(hint ?? ""))" }
    /// The daemon's hint, or what the app knows about well-known system processes.
    var caption: String {
        if let hint, !hint.isEmpty { return hint }
        return Self.known[name] ?? ""
    }

    private static let known = [
        "WindowServer": "Draws the screen", "kernel_task": "macOS kernel", "mds_stores": "Spotlight indexing",
        "mds": "Spotlight indexing", "mdworker_shared": "Spotlight indexing", "swift-frontend": "Swift compiler",
        "backupd": "Time Machine", "bird": "iCloud Drive", "cloudd": "iCloud", "photoanalysisd": "Photos analysis",
        "coreaudiod": "Sound", "launchd": "Starts every process", "XprotectService": "Malware scan",
    ]
}

struct ProcessSnapshot: Decodable, Sendable, Equatable {
    var updated: Double
    var interval: Double
    var totalWatts: Double
    var processes: [ProcessEntry]

    /// Before the daemon's second sample there is nothing to show yet.
    var isMeasuring: Bool { updated == 0 && processes.isEmpty }
}

/// Talks to fancurve over its Unix socket: one line per connection, one reply line.
struct DaemonClient: Sendable {
    enum Failure: Error, Equatable {
        case unavailable
        case refused(String)
        case badReply
    }

    var path = ProcessInfo.processInfo.environment["FANCURVE_SOCKET"] ?? "/var/run/fancurve.sock"

    static func profile(_ source: StatusV2.PowerSource, _ profile: Profile) -> String {
        "profile \(source.rawValue) \(profile.rawValue)"
    }
    static func manual(percent: Int, duration: ManualDuration) -> String { manual(percent: percent, timer: .choice(duration)) }
    static func manual(percent: Int, timer: ManualTimer) -> String {
        "manual \(min(max(percent, 0), 100)) \(timer.seconds)"
    }

    /// The footer's words for a command that failed.
    static func notice(for error: any Error, emergencyOn: Double) -> String {
        switch error {
        case Failure.refused("max-cooling"): "Not available while the chip is at \(Format.degrees(emergencyOn)) °C or more."
        case Failure.refused(let reason): "fancurve refused: \(reason)"
        default: "fancurve didn’t answer"
        }
    }
    static let auto = "auto"
    static func keepAwake(_ on: Bool) -> String { "keep-awake \(on ? "on" : "off")" }

    /// Sends a command that changes something; throws unless the daemon answers `ok`.
    func command(_ request: String) async throws {
        let reply = try await send(request)
        if reply == "ok" { return }
        throw reply.hasPrefix("error") ? Failure.refused(String(reply.dropFirst(5)).trimmingCharacters(in: .whitespaces)) : .badReply
    }

    func processes() async throws -> ProcessSnapshot {
        let reply = try await send("procs")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard var snapshot = try? decoder.decode(ProcessSnapshot.self, from: Data(reply.utf8)) else { throw Failure.badReply }
        for index in snapshot.processes.indices { snapshot.processes[index].sampled = snapshot.updated }
        return snapshot
    }

    func send(_ request: String) async throws -> String {
        let path = path
        return try await Task.detached { try Self.exchange(path: path, line: request) }.value
    }

    /// Blocking, at most 2 s per read or write and no new read past `limit`: never call it on the main thread.
    static func exchange(path: String, line: String, limit: Duration = .seconds(4)) throws -> String {
        let deadline = ContinuousClock.now + limit
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw Failure.unavailable }

        let request = Array((line + "\n").utf8)
        var sent = 0
        while sent < request.count {
            let count = request[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { throw Failure.unavailable }
            sent += count
        }
        var reply = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while reply.count < 1_048_576, !reply.contains(10) {
            guard ContinuousClock.now < deadline else { throw Failure.unavailable }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { throw Failure.unavailable }
            if count == 0 { break }
            reply.append(contentsOf: buffer[..<count])
        }
        let text = String(decoding: reply.prefix { $0 != 10 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.badReply }
        return text
    }
}
