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

    @Test func `the energy mode shows only the power adapter on a desktop with or without the daemon`() {
        let smc = Samples.smc(manual: false)
        let desktop = KeepAwake.Snapshot(hasBattery: false)
        let fallback = PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: Samples.now, awake: desktop)
        #expect(fallback.settings.energy.isEmpty)
        #expect(fallback.energyRows == [EnergyRow(source: .ac)])
        let fields = Samples.v2(["energy_mode": ["ac": 1, "battery": -1], "energy_high_power": ["ac": false]])
        let status = Samples.status(fields)
        let loaded = PanelModel.make(status: status, smc: smc, fallbackCurve: .standard, now: Samples.now, awake: desktop)
        #expect(loaded.energyRows == [EnergyRow(source: .ac, mode: 1, choice: 1, modes: [0, 1])])
        let laptop = PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: Samples.now)
        #expect(laptop.energyRows.map(\.source) == [.ac, .battery])
    }

    @Test func `settings on a desktop have no charger notification and only the power adapter profile`() {
        let smc = Samples.smc(manual: false)
        let desktop = PanelModel.make(status: Samples.status(Samples.v2()), smc: smc, fallbackCurve: .standard, now: Samples.now,
                                      awake: KeepAwake.Snapshot(hasBattery: false)).settings
        #expect(desktop.profileSources == [.ac])
        #expect(SettingsTab.general.sections.filter(desktop.shows) == [.openAtLogin, .language, .calls])
        #expect(SettingsTab.fans.sections.filter(desktop.shows) == [.profiles])
        let laptop = PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: Samples.now).settings
        #expect(laptop.profileSources == [.ac, .battery])
        #expect(SettingsTab.general.sections.filter(laptop.shows) == SettingsTab.general.sections)
    }

    @Test func `the desktop notes omit the battery clause and the low battery warning`() {
        #expect(EnergyWords.hotNote(hasBattery: false, paused: true) == "At 68 °C or more, so the fans can cool it.")
        let details = EnergyWords.hotDetails(hasBattery: false)
        #expect(!details.localizedCaseInsensitiveContains("battery"))
        #expect(details.contains("on average for half a minute") && details.hasSuffix("once it has cooled down."))
        #expect(EnergyWords.hotDetails(hasBattery: true) == details + " On battery, only above 20% charge.")
        #expect(EnergyWords.hotNote(hasBattery: true, paused: true).contains("Paused: the battery is at 20% or less."))
        #expect(KeepAwake.Words.caption(.init(hasBattery: false)) == "The Mac sleeps as usual.")
        #expect(EnergyWords.modeNote(hasBattery: false) == "During a call, fancurve keeps the energy mode no higher than Automatic.")
    }

    @Test func `battery status does not surface in desktop Overview or in the menu bar`() {
        let fields = Samples.v2(["keep_awake": ["enabled": true, "active": false], "keep_awake_blocked": "battery_low"])
        let desktop = KeepAwake.Snapshot(choice: .h1, state: .paused(.battery), hasBattery: false)
        let model = PanelModel.make(status: Samples.status(fields), smc: Samples.smc(manual: false),
                                    fallbackCurve: .standard, now: Samples.now, awake: desktop, charger: .init(state: .notEnough))
        #expect(!model.settings.keepAwakeBatteryLow && !model.awakeBlocked && model.statusLine == nil)
        #expect(model.profile.source == "Power adapter" && model.profile.other == nil)
        #expect(!model.hasLid && model.charger.state == .absent && !model.menu.charger)
        #expect(!model.menu.accessibilityLabel.lowercased().contains("battery"))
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
