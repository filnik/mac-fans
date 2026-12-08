import Foundation
import Testing
@testable import FanMonitor

/// The curve of a fancurve that comes down one level at a time (PROTOCOL.md, Profiles).
private var steps: [String: Any] {
    ["thresholds": [68, 75, 82, 88, 94], "rpm": [0, 2500, 3200, 4000, 4800, -1], "hysteresis": 4, "hold": 180, "hold_far": 60,
     "step": 20, "step_slow": 30, "hold_last": 90, "busy_cpu": 150, "emergency_on": 105, "emergency_off": 100]
}

private func panel(_ changes: [String: Any] = [:], app: AppVersion? = nil) -> PanelModel {
    var fields = Samples.v2(["curve": steps, "energy_override": ["ac": NSNull(), "battery": NSNull()], "keep_awake_blocked": NSNull()])
    fields.merge(changes) { $1 }
    return PanelModel.make(
        status: Samples.status(fields), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now, app: app)
}

private func descent(_ reason: String, name: String = "java", hint: String = "Gradle daemon") -> [String: Any] {
    ["reason": reason, "process": reason == "no_process" ? NSNull() : ["pid": 812, "name": name, "hint": hint, "cpu": 612] as Any]
}

struct DescentCardTests {
    @Test func `while the fans hold the card says who they wait for and how they will come down`() {
        #expect(panel(["descent": descent("process_busy")]).card.detail
            == "Holding while Gradle daemon is busy. Below 78 °C the fans come down a level every 3 min.")
        #expect(panel(["descent": descent("process_busy", hint: "")]).card.detail
            == "Holding while java is busy. Below 78 °C the fans come down a level every 3 min.")
        #expect(panel(["descent": descent("process_done")]).card.detail == "Band 82–88 °C. Below 78 °C the fans come down a level every 20 s.")
        let nobody = "Band 82–88 °C. Below 78 °C the fans come down a level at a time: after 3 min, then every 30 s."
        #expect(panel(["descent": descent("no_process")]).card.detail == nobody)
        // No descent in the status, or a reason from a newer fancurve: nobody to name.
        #expect(panel().card.detail == nobody && panel(["descent": NSNull()]).card.detail == nobody)
        #expect(panel(["descent": descent("something_new")]).card.detail == nobody)
        #expect(panel(["descent": descent("process_busy")]).card.title == "fancurve holds the fans at 4,000 rpm")
    }

    @Test func `the lowest speed says how long before the fans go back to Apple`() {
        let lowest: [String: Any] = ["average": 70.8, "level": 1, "curve_level": 1, "target_rpm": 2500]
        #expect(panel(lowest).card.detail == "Band 68–75 °C. Below 64 °C for 90 s the fans go back to Apple.")
        #expect(panel(lowest.merging(["descent": descent("process_done")]) { $1 }).card.detail
            == "Band 68–75 °C. Below 64 °C for 90 s the fans go back to Apple.")
        #expect(panel(lowest.merging(["descent": descent("process_busy", hint: "")]) { $1 }).card.detail
            == "Holding while java is busy. Below 64 °C for 3 min the fans go back to Apple.")
    }

    @Test func `a pending step says why the fans slow down and counts down to the level below`() {
        let pending: [String: Any] = ["average": 76.9, "down_in": 12.5, "down_to_rpm": 3200, "down_hold": 20]
        let rule = "The fans come down a level at a time while the average stays below 78 °C."
        let done = panel(pending.merging(["descent": descent("process_done")]) { $1 })
        #expect(done.card.icon == .timer && done.card.title == "Down to 3,200 rpm in 0:11")
        #expect(done.card.detail == "Slowing down: Gradle daemon has finished. " + rule)
        let busy = panel(pending.merging(["descent": descent("process_busy", hint: ""), "down_in": 131.5, "down_hold": 180]) { $1 })
        #expect(busy.card.title == "Down to 3,200 rpm in 2:10" && busy.card.detail == "Holding while java is busy. " + rule)
        #expect(panel(pending.merging(["descent": descent("no_process")]) { $1 }).card.detail == rule)
        let last = panel(["average": 60, "level": 1, "curve_level": 1, "target_rpm": 2500, "down_in": 61.5, "down_to_rpm": 0, "down_hold": 90])
        #expect(last.card.title == "Back to Apple in 1:00")
        #expect(last.card.detail == "The fans come down a level at a time while the average stays below 64 °C.")
    }

    @Test func `a cool chip lets the fans come down with the process still at work and the card says so`() {
        let pending: [String: Any] = ["average": 60.5, "down_in": 22.5, "down_to_rpm": 3200, "down_hold": 30]
        let cool = panel(pending.merging(["descent": descent("chip_cool")]) { $1 })
        #expect(cool.card.icon == .timer && cool.card.title == "Down to 3,200 rpm in 0:21")
        #expect(cool.card.detail == "Coming down: the chip has cooled. The fans come down a level at a time while the average stays below 64 °C.")
        let last = panel(["average": 60, "level": 1, "curve_level": 1, "target_rpm": 2500, "down_in": 61.5, "down_to_rpm": 0, "down_hold": 90,
                          "descent": descent("chip_cool")])
        #expect(last.card.title == "Back to Apple in 1:00")
        #expect(last.card.detail == "Coming down: the chip has cooled. The fans come down a level at a time while the average stays below 64 °C.")
        // With no step pending the fans wait as with nobody to name.
        #expect(panel(["descent": descent("chip_cool")]).card.detail
            == "Band 82–88 °C. Below 78 °C the fans come down a level at a time: after 3 min, then every 30 s.")
        let read = Samples.status(Samples.v2(["descent": descent("chip_cool")]))?.v2?.descent
        #expect(read?.reason == .chipCool && read?.process?.label == "Gradle daemon")
    }

    @Test func `the Apple profile chosen with the fans up says they come down and are then left to macOS`() {
        // 20 s a level, nobody waited for (PROTOCOL.md, Profiles).
        let apple: [String: Any] = ["profile": "apple", "profile_ac": "apple", "down_in": 16.5, "down_to_rpm": 3200, "down_hold": 20,
                                    "descent": descent("no_process")]
        let down = panel(apple)
        #expect(down.card.icon == .timer && down.card.title == "Down to 3,200 rpm in 0:15")
        #expect(down.card.detail == "This profile leaves them to macOS.")
        let last = panel(apple.merging(["level": 1, "curve_level": 1, "target_rpm": 2500, "down_in": 11.5, "down_to_rpm": 0]) { $1 })
        #expect(last.card.title == "Back to Apple in 0:10" && last.card.detail == "This profile leaves them to macOS.")
        // Before the first step is counted.
        #expect(panel(["profile": "apple", "profile_ac": "apple"]).card.detail == "Band 82–88 °C. This profile leaves them to macOS.")
        // In Power Nap the Apple profile runs Moderate's curve: the average decides, as with Moderate.
        #expect(panel(apple.merging(["dark": true]) { $1 }).card.detail
            == "The fans come down a level at a time while the average stays below 78 °C.")
    }

    @Test func `a step held only by the reading of the moment says so and counts nothing down`() {
        let held = panel(["average": 76.9, "down_in": 0, "down_to_rpm": 3200, "down_hold": 20, "descent": descent("process_done")])
        #expect(held.card.title == "Down to 3,200 rpm when the reading drops")
        #expect(held.card.detail == "The average is low enough, but the hottest sensor still reads 82 °C or more.")
        let last = panel(["average": 60, "level": 1, "curve_level": 1, "target_rpm": 2500, "down_in": 0, "down_to_rpm": 0, "down_hold": 90])
        #expect(last.card.title == "Back to Apple when the reading drops")
        #expect(last.card.detail == "The average is low enough, but the hottest sensor still reads 68 °C or more.")
    }

    @Test func `the pid of the process is never read or shown`() {
        let pending: [String: Any] = ["average": 76.9, "down_in": 12.5, "down_to_rpm": 3200, "down_hold": 20]
        for reason in ["process_busy", "process_done"] {
            for changes in [[:], pending] {
                let model = panel(changes.merging(["descent": descent(reason)]) { $1 })
                let shown = [model.card.title, model.card.detail, model.footer, model.menu.accessibilityLabel, model.hand.caption ?? ""]
                #expect(!shown.contains { $0.contains("812") }, "\(reason)")
            }
        }
        let read = Samples.status(Samples.v2(["descent": descent("process_busy")]))?.v2?.descent
        #expect(read?.reason == .processBusy && read?.process?.name == "java" && read?.process?.label == "Gradle daemon")
        // What the app keeps of the process has no pid in it.
        #expect(read?.process.map { Mirror(reflecting: $0).children.compactMap(\.label) } == ["name", "hint"])
    }

    @Test func `a fancurve that comes down in one jump keeps the words that describe it`() {
        let old = PanelModel.make(status: Samples.status(Samples.v2()), smc: Samples.smc(manual: true), fallbackCurve: .standard, now: Samples.now)
        #expect(old.card.detail == "Band 82–88 °C. The fans slow down after 3 min below 78 °C.")
    }
}

struct EnergyModeSettingsTests {
    private func rows(_ changes: [String: Any]) -> [EnergyRow] { panel(changes).settings.energy }
    private func mode(ac: Int, battery: Int = 0) -> [String: Any] { ["ac": ac, "battery": battery, "error": NSNull()] }

    @Test func `each power source shows the mode in effect whatever the fan profile is`() {
        let model = panel(["profile": "aggressive", "profile_ac": "aggressive", "energy_mode": mode(ac: 2, battery: 1)])
        #expect(model.settings.energy == [EnergyRow(source: .ac, mode: 2, choice: 2), EnergyRow(source: .battery, mode: 1, choice: 1)])
        #expect(model.settings.energyAvailable && model.settings.ac == .aggressive)
        #expect(EnergyRow.name(0) == "Automatic" && EnergyRow.name(1) == "Low Power" && EnergyRow.name(2) == "High Power")
    }

    @Test func `a call holds Automatic and says what comes back when it ends`() {
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "target_rpm": 0]
        let quiet = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": ["ac": ["by": "quiet", "after": 2], "battery": NSNull()]]) { $1 })
        #expect(quiet[0] == EnergyRow(source: .ac, mode: 0, choice: 2, caption: "Automatic for the call. High Power when it ends."))
    }

    @Test func `a call that holds Low Power says so`() {
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "target_rpm": 0]
        let held = rows(call.merging(["energy_mode": mode(ac: 1), "energy_override": ["ac": ["by": "quiet", "after": 2, "mode": 1], "battery": NSNull()]]) { $1 })
        #expect(held[0] == EnergyRow(source: .ac, mode: 1, choice: 2, caption: "Low Power for the call. High Power when it ends."))
    }

    @Test func `a call says Low Power only once macOS reports it on that source`() {
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "target_rpm": 0]
        let override: [String: Any] = ["ac": ["by": "quiet", "after": 2, "mode": 1], "battery": NSNull()]
        let waiting = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": override,
                                         "energy_mode_pending": ["ac": 1, "battery": NSNull()]]) { $1 })
        #expect(waiting[0] == EnergyRow(source: .ac, mode: 0, choice: 2, caption: "Applying Low Power…"))
        let refused = rows(call.merging(["energy_mode": mode(ac: 0), "energy_override": override]) { $1 })
        #expect(refused[0] == EnergyRow(source: .ac, mode: 0, choice: 2, caption: nil))
    }

    @Test func `a call says Automatic only once macOS reports Automatic on that source`() {
        let call: [String: Any] = ["quiet": ["active": true, "until": 1_764_680_150.0], "reason": "quiet", "level": 0, "target_rpm": 0]
        let override: [String: Any] = ["ac": ["by": "quiet", "after": 2, "mode": 0], "battery": NSNull()]
        let kept = rows(call.merging(["energy_mode": mode(ac: 2), "energy_override": override]) { $1 })
        #expect(kept[0] == EnergyRow(source: .ac, mode: 2, choice: 2, caption: nil))
        let applying = rows(call.merging(["energy_mode": mode(ac: 2), "energy_override": override,
                                          "energy_mode_pending": ["ac": 0, "battery": NSNull()]]) { $1 })
        #expect(applying[0].caption == "Applying Automatic…")
    }

    @Test func `the call releases an external change`() {
        // A call that let go says nothing: the mode is simply the one set.
        let call = rows(["energy_mode": mode(ac: 1), "energy_override": ["ac": ["by": "quiet", "after": 1, "released": true], "battery": NSNull()]])
        #expect(call[0] == EnergyRow(source: .ac, mode: 1, choice: 1))
    }

    @Test func `a source without a mode and a fancurve without the command offer nothing to choose`() {
        let unknown = rows(["energy_mode": mode(ac: 0, battery: -1)])
        #expect(unknown[1] == EnergyRow(source: .battery, mode: nil, choice: nil))
        var fields = Samples.v2()
        fields["energy_override"] = nil
        let old = PanelModel.make(status: Samples.status(fields), smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
        #expect(!old.settings.energyAvailable && old.settings.energy.map(\.mode) == [0, 0])
        #expect(PanelModel.make(status: nil, smc: SMCSample(), fallbackCurve: .standard, now: Samples.now).settings.energy.isEmpty)
    }

    @Test func `the command names the source and the mode and its refusals have words`() {
        #expect(DaemonClient.energyMode(.ac, 2) == "energy-mode ac 2")
        #expect(DaemonClient.energyMode(.battery, 0) == "energy-mode battery 0")
        #expect(DaemonClient.energyMode(.battery, 7) == "energy-mode battery 2" && DaemonClient.energyMode(.ac, -1) == "energy-mode ac 0")
        #expect(EnergyModeError.notice(for: DaemonClient.Failure.refused("no powermode"))
            == "This Mac does not report an energy mode for this power source.")
        #expect(EnergyModeError.notice(for: DaemonClient.Failure.refused("permission denied")) == nil)
    }
}

struct KeepAwakeBlockedTests {
    @Test func `a low battery is said where keep awake is shown`() {
        let blocked: [String: Any] = ["power_source": "battery", "keep_awake": ["enabled": true, "active": false], "keep_awake_blocked": "battery_low"]
        let hot = panel(blocked)
        #expect(hot.awakeBlocked && !hot.keepingAwake && hot.settings.keepAwakeBatteryLow)
        // Cool: nothing to keep awake for, so the Overview says nothing; Settings still does.
        let cool = panel(blocked.merging(["average": 60.0]) { $1 })
        #expect(!cool.awakeBlocked && cool.settings.keepAwakeBatteryLow)
        let fine = panel()
        #expect(!fine.awakeBlocked && fine.keepingAwake && !fine.settings.keepAwakeBatteryLow)
        #expect(!panel(["keep_awake_blocked": "something_new"]).settings.keepAwakeBatteryLow)
    }
}

struct ServiceVersionTests {
    private func older(_ version: String, _ build: Int, than app: String, _ appBuild: Int) -> Bool {
        StatusV2.Service(version: version, build: build).isOlder(than: AppVersion(version: app, build: appBuild))
    }

    @Test func `a service is older by its version and then by its build`() {
        #expect(older("0.1.0", 1, than: "0.1.0", 2))
        #expect(!older("0.1.0", 1, than: "0.1.0", 1) && !older("0.1.0", 3, than: "0.1.0", 2))
        // By number, not by letter.
        #expect(older("0.9.0", 9, than: "0.10.0", 1) && !older("0.10.0", 1, than: "0.9.0", 9))
        #expect(older("0.1.9", 9, than: "0.2", 1) && !older("0.2.0", 1, than: "0.1.9", 9))
        #expect(!older("1.0", 1, than: "1.0.0", 1) && !older("1.0.0", 1, than: "1", 1))
        // "dev", from a build without the version: the build decides.
        #expect(older("dev", 0, than: "0.1.0", 1) && !older("dev", 1, than: "0.1.0", 1))
        #expect(AppVersion.numbers("0.10.2") == [0, 10, 2] && AppVersion.numbers("dev") == nil && AppVersion.numbers("1..2") == nil)
    }

    @Test func `a service older than the app needs updating and one as new does not`() {
        #expect(panel(app: AppVersion(version: "0.1.0", build: 2)).link == .needsUpdate)
        #expect(panel(app: AppVersion(version: "0.2.0", build: 1)).link == .needsUpdate)
        #expect(panel(app: AppVersion(version: "0.1.0", build: 1)).link == .ready)
        // Outside the app bundle there is no version to compare with.
        #expect(panel(app: nil).link == .ready)
        let old = panel(app: AppVersion(version: "0.1.0", build: 2))
        #expect(old.footer == "fancurve update pending" && !old.footerIsWarning && old.hand.enabled)
    }
}
