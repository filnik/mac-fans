import Foundation
import Testing
@testable import FanMonitor

/// The energy mode chosen in the app can wait for a call (PROTOCOL.md, Energy mode chosen by the user).
struct EnergyChoiceTests {
    private let apple: [String: Any] = [
        "profile": "apple", "profile_ac": "apple", "curve": NSNull(), "reason": "apple", "level": 0, "curve_level": 0, "target_rpm": 0,
    ]
    private func rows(_ changes: [String: Any]) -> [EnergyRow] {
        let fields = Samples.v2(apple).merging(changes) { $1 }
        return PanelModel.make(status: Samples.status(fields), smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
            .settings.energy
    }
    private func mode(ac: Int) -> [String: Any] { ["ac": ac, "battery": 0, "error": NSNull()] }
    private func held(by owner: String, after: Int, released: Bool, choice: Int? = nil) -> [String: Any] {
        var ac: [String: Any] = ["by": owner, "after": after, "released": released]
        if let choice { ac["choice"] = choice }
        return ["ac": ac, "battery": NSNull()]
    }

    @Test func spawnFailureUsesTheLocalizedPowerError() {
        #expect(EnergyModeError.message("pmset failed") == EnergyModeError.message("pmset timed out"))
    }

    @Test func fanProfilesAndPendingChoice() {
        #expect(Profile.allCases == [.apple, .moderate, .aggressive])
        let waiting = rows(["profile": "apple", "profile_ac": "apple", "energy_mode": mode(ac: 1),
                            "energy_mode_pending": ["ac": 2, "battery": NSNull()]])
        #expect(waiting[0].mode == 1 && waiting[0].choice == 2 && waiting[0].caption != nil)
        #expect(ServiceSettings.parse("user_powermode_ac=1").pending.isEmpty)
    }

    @Test func overviewShowsQuietTransition() {
        let fields = Samples.v2(["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet",
                                 "energy_mode": mode(ac: 2), "energy_mode_pending": ["ac": 0]])
        let panel = PanelModel.make(status: Samples.status(fields), smc: Samples.smc(manual: false),
                                    fallbackCurve: .standard, now: Samples.now)
        #expect(panel.card.detail.contains("Applying Automatic…"))
        #expect(!panel.card.detail.contains("stays on"))
    }

    @Test func pendingAcknowledgementIsScopedToEnergyCommands() async throws {
        let daemon = try FakeDaemon { _ in "ok pending" }
        let client = DaemonClient(path: daemon.path)
        try await client.command("energy-mode ac 2")
        await #expect(throws: DaemonClient.Failure.badReply) { try await client.command("auto") }
    }

    @Test func `a call says the choice comes back and not the mode of the profile`() {
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet"]
        let waiting = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": held(by: "quiet", after: 2, released: false, choice: 2)]) { $1 })
        #expect(waiting[0] == EnergyRow(source: .ac, mode: 0, choice: 2, caption: "Automatic for the call. High Power when it ends."))
        let saved = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": held(by: "quiet", after: 1, released: false)]) { $1 })
        #expect(saved[0].caption == "Automatic for the call. Low Power when it ends.")
    }
}
