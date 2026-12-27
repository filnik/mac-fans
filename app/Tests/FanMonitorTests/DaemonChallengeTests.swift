import Foundation
import Testing
@testable import FanMonitor

struct DaemonChallengeTests {
    /// Exercise the public client over a private Unix listener. The server records both lines on one connection.
    private func roundTrip(challenge: String, final: String = "ok") async throws -> (String?, [String]) {
        let peer = try SlowPeer { peer, fd in
            guard peer.readLine(fd) else { return }
            peer.send(fd, challenge)
            if peer.readLine(fd) { peer.send(fd, final) }
        }
        let result = try? await DaemonClient(path: peer.path).send("auto")
        peer.finish()
        return (result, peer.lines)
    }

    @Test func commandFailuresUseLocalizedTimeoutAndFanlessMessages() {
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("no fans"), emergencyOn: 105)
            == String(localized: "This Mac has no fans"))
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("timeout"), emergencyOn: 105)
            == String(localized: "The fan service timed out. Try again."))
    }

    @Test func `answers the challenge and reads the final result on the same connection`() async throws {
        for final in ["ok", "error permission denied"] {
            let (reply, lines) = try await roundTrip(challenge: "challenge 0123456789abcdef", final: final)
            #expect(reply == final)
            #expect(lines == ["auto", "response 0123456789abcdef"])
        }
    }

    @Test func `rejects malformed challenges and unsolicited data`() async throws {
        for bad in ["12", "0123456789abcdeg", "0123456789abcdef ", "0123456789abcdef\nok"] {
            let (reply, lines) = try await roundTrip(challenge: "challenge " + bad)
            #expect(reply == nil && lines == ["auto"])
        }
    }

    @Test func `denial identifies the build that needs authorization`() {
        #expect(DaemonClient.notice(for: DaemonClient.Failure.refused("permission denied"), emergencyOn: 105)
            == "This build of Fan Monitor is not authorized to change settings.")
    }
}
