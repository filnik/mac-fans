import Foundation
import Testing
@testable import FanMonitor

struct DaemonChallengeTests {
    /// Exercise the public client over a private Unix listener. The server records both lines on one connection.
    private func roundTrip(challenge: String, final: String = "ok") async throws -> (String?, [String]) {
        let path = "/tmp/fc-\(UUID().uuidString).sock"
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { throw POSIXError(.EIO) }
        defer { close(server); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(server, 1) == 0 else { throw POSIXError(.EIO) }
        let peer = Task.detached { () -> [String] in
            var ready = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 2000) > 0 else { return [] }
            let fd = accept(server, nil, nil)
            guard fd >= 0 else { return [] }
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on)))
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            func readLine() -> String? {
                var bytes = [UInt8](), byte: UInt8 = 0
                while bytes.count < 256, read(fd, &byte, 1) == 1 {
                    if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
                    bytes.append(byte)
                }
                return nil
            }
            guard let request = readLine() else { return [] }
            _ = Array(challenge.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard let response = readLine() else { return [request] }
            _ = Array((final + "\n").utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            return [request, response]
        }
        let result = try? await DaemonClient(path: path).send("auto")
        return (result, await peer.value)
    }

    @Test func commandFailuresUseLocalizedTimeoutAndFanlessMessages() {
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("no fans"), emergencyOn: 105)
            == String(localized: "This Mac has no fans"))
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("timeout"), emergencyOn: 105)
            == String(localized: "The fan service timed out. Try again."))
    }

    @Test func `answers the challenge and reads the final result on the same connection`() async throws {
        for final in ["ok", "error permission denied"] {
            let (reply, lines) = try await roundTrip(challenge: "challenge 0123456789abcdef\n", final: final)
            #expect(reply == final)
            #expect(lines == ["auto", "response 0123456789abcdef"])
        }
    }

    @Test func `rejects malformed challenges and unsolicited data`() async throws {
        for bad in ["12", "0123456789abcdeg", "0123456789abcdef ", "0123456789abcdef\nok"] {
            let (reply, lines) = try await roundTrip(challenge: "challenge " + bad + "\n")
            #expect(reply == nil && lines == ["auto"])
        }
    }

    @Test func `denial identifies the build that needs authorization`() {
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("permission denied"), emergencyOn: 105)
            == "This build of Fan Monitor is not authorized to change settings.")
    }
}
