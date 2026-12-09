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

    /// (9 Dec 2026) A Mac without High Power, like a 16" M1 Pro, has only `lowpowermode`: the menu offers Automatic and
    /// Low Power there, never High Power. A fancurve that does not say offers all three, as before.
    @Test func `the menu offers High Power only where the Mac has it`() {
        let noHigh = rows(["energy_mode": mode(ac: 1), "energy_high_power": ["ac": false, "battery": false]])
        #expect(noHigh.map(\.modes) == [[0, 1], [0, 1]])
        #expect(noHigh[0] == EnergyRow(source: .ac, mode: 1, choice: 1, caption: nil, modes: [0, 1]))
        #expect(rows(["energy_high_power": ["ac": true, "battery": true]]).map(\.modes) == [[0, 1, 2], [0, 1, 2]])
        // one source each way, and a source fancurve has not read yet (null): High Power stays where it is not ruled out
        #expect(rows(["energy_high_power": ["ac": false, "battery": true]]).map(\.modes) == [[0, 1], [0, 1, 2]])
        #expect(rows(["energy_high_power": ["ac": NSNull(), "battery": false]]).map(\.modes) == [[0, 1, 2], [0, 1]])
        // an older fancurve, and a value that is not a boolean
        #expect(rows([:]).map(\.modes) == [[0, 1, 2], [0, 1, 2]])
        #expect(rows(["energy_high_power": ["ac": "no", "battery": 0]]).map(\.modes) == [[0, 1, 2], [0, 1, 2]])
        #expect(rows(["energy_high_power": "false"]).map(\.modes) == [[0, 1, 2], [0, 1, 2]])
        // a call on a Mac without High Power: Low Power for the call, Automatic after, and still the two modes
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet",
                                   "energy_high_power": ["ac": false, "battery": false], "energy_mode": mode(ac: 1),
                                   "energy_override": ["ac": ["by": "quiet", "after": 0, "released": false, "choice": 0, "mode": 1], "battery": NSNull()]]
        #expect(rows(call)[0] == EnergyRow(source: .ac, mode: 1, choice: 0, caption: "Low Power for the call. Automatic when it ends.", modes: [0, 1]))
    }

    @Test func `a refusal for High Power says this Mac has none`() {
        #expect(EnergyModeError.notice(for: DaemonClient.Failure.refused("no high power")) == "This Mac has no High Power Mode.")
        // the same words for a choice of it that fancurve settled as Automatic (the status error, review of 9 Dec)
        #expect(EnergyModeError.message("no high power on ac") == "This Mac has no High Power Mode.")
        #expect(EnergyModeError.message("no high power on battery") == "This Mac has no High Power Mode.")
        #expect(EnergyModeError.notice(for: DaemonClient.Failure.refused("no powermode")) == EnergyModeError.message("no powermode for "))
        #expect(EnergyModeError.notice(for: DaemonClient.Failure.refused("bad value")) == nil)
    }

    @Test func `a call says the choice comes back and not the mode of the profile`() {
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet"]
        let waiting = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": held(by: "quiet", after: 2, released: false, choice: 2)]) { $1 })
        #expect(waiting[0] == EnergyRow(source: .ac, mode: 0, choice: 2, caption: "Automatic for the call. High Power when it ends."))
        let saved = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": held(by: "quiet", after: 1, released: false)]) { $1 })
        #expect(saved[0].caption == "Automatic for the call. Low Power when it ends.")
    }
}
