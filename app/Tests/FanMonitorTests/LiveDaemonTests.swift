import Foundation
import Testing
@testable import FanMonitor

/// Against the real fancurve loop in the simulator: run by scripts/integration.sh, skipped everywhere else.
/// `FANCURVE_LIVE` is the file the simulator reads the chip temperature from.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FANCURVE_LIVE"] != nil))
struct LiveDaemonTests {
    private final class Session {
        var notifier = EventNotifier()
        var notifications: [Double] = []
        var seen: [String] = []

        /// The status file as the app reads it; the simulator's clock runs ahead, so "now" is the file's own time.
        func status() -> FancurveStatus? {
            guard let data = FileManager.default.contents(atPath: FancurveStatus.path),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let updated = object["updated"] as? Double else { return nil }
            let status = FancurveStatus.current(from: data, now: Date(timeIntervalSince1970: updated))
            if let event = status?.v2?.event {
                if seen.last != "\(event.seq) \(event.type)" { seen.append("\(event.seq) \(event.type)") }
                if let time = notifier.manualEnded(by: event, ring: { RingFile.events() }) { notifications.append(time) }
            }
            return status
        }

        func wait(_ what: String, seconds: Double = 12, until done: (FancurveStatus) -> Bool) async -> FancurveStatus? {
            let deadline = Date.now.addingTimeInterval(seconds)
            var last: FancurveStatus?
            while Date.now < deadline {
                last = status()
                if let last, done(last) {
                    print("LIVE pass: \(what)")
                    return last
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            print("LIVE FAIL: \(what); last status \(String(describing: last))")
            Issue.record("timed out: \(what)")
            return nil
        }
    }

    private func setTemperature(_ value: Double) throws {
        try "\(value)\n".write(toFile: ProcessInfo.processInfo.environment["FANCURVE_LIVE"] ?? "", atomically: true, encoding: .utf8)
    }

    private func check(_ what: String, _ condition: Bool) {
        print("LIVE \(condition ? "pass" : "FAIL"): \(what)")
        #expect(condition, Comment(rawValue: what))
    }

    @Test func `the app reads and drives the real daemon`() async throws {
        let session = Session(), client = DaemonClient()

        let first = await session.wait("status v2 parses") { $0.v2 != nil && !$0.warming }
        check("starts on Moderate on the power adapter with no event", first?.v2?.profile == .moderate && first?.v2?.powerSource == .ac
            && first?.v2?.event == .init(seq: 0, type: "", time: 0) && first?.curve?.holdFar == 60)

        var snapshot = try await client.processes()
        for _ in 0..<100 where snapshot.isMeasuring {
            try await Task.sleep(for: .milliseconds(50))
            snapshot = try await client.processes()
        }
        check("procs parses (\(snapshot.processes.count) processes, \(Format.watts(snapshot.totalWatts)))",
              !snapshot.processes.isEmpty && snapshot.interval > 0 && snapshot.processes.allSatisfy { $0.pid > 0 && !$0.name.isEmpty })

        try setTemperature(80)
        _ = await session.wait("the curve takes the fans at 80 °C") { $0.reason == .curve && $0.level >= 2 && $0.targetRpm >= 3200 }

        try await client.command(DaemonClient.profile(.ac, .aggressive))
        _ = await session.wait("profile ac aggressive shows in the status") {
            $0.v2?.profile == .aggressive && $0.v2?.profileAc == .aggressive && $0.curve == Profile.aggressive.curve.map {
                var curve = $0
                curve.holdFar = 60
                curve.step = 20
                curve.stepSlow = 30
                curve.holdLast = 90
                curve.rpmFans = [curve.rpm, curve.rpm]  // both fans have the reference maximum (live_main.c): the curve's own rpm
                return curve
            }
        }

        try await client.command(DaemonClient.manual(percent: 40, duration: .fifteenMinutes))
        let manual = await session.wait("manual 40 900 shows in the status") { $0.manual?.percent == 40 && $0.reason == .manual }
        check("manual has its timer and fan 0's rpm", abs((manual?.manual?.until ?? 0) - (manual?.updated ?? 0) - 900) < 30
            && manual?.targetRpm == ManualSpeed.rpm(percent: 40, minimum: 1200, maximum: 5777))

        try setTemperature(106)
        let hot = await session.wait("max cooling ends manual") { $0.reason == .emergency && $0.manual == nil && $0.level == 6 }
        check("the status shows manual_off_max_cooling", hot?.v2?.event?.type == StatusV2.Event.manualOffMaxCooling)
        var refused = false
        do { try await client.command(DaemonClient.manual(percent: 10, duration: .untilSwitchBack)) } catch DaemonClient.Failure.refused("max-cooling") { refused = true }
        check("manual is refused with max-cooling meanwhile", refused)
        if let hot {
            let model = PanelModel.make(status: hot, smc: SMCSample(), fallbackCurve: .standard, now: Date(timeIntervalSince1970: hot.updated))
            check("the panel says max cooling and that manual is off", model.card.title == "Max cooling: fans at full speed"
                && model.card.detail.contains("so manual mode is off") && !model.hand.enabled)
        }

        try setTemperature(75)
        _ = await session.wait("max cooling ends below 100 °C") { $0.reason == .curve }
        try await client.command(DaemonClient.manual(percent: 40, duration: .fifteenMinutes))
        _ = await session.wait("manual again after max cooling") { $0.manual?.percent == 40 }
        try await client.command(DaemonClient.auto)
        _ = await session.wait("auto shows in the status") { $0.manual == nil && $0.reason == .curve && $0.v2?.event?.type == "manual_off" }

        try await client.command(DaemonClient.keepAwake(false))
        _ = await session.wait("keep-awake off shows in the status") { $0.v2?.keepAwake == .init(enabled: false, active: false) }

        // Leave the daemon as the renders want it, and give the per-minute rings a few records.
        try await client.command(DaemonClient.keepAwake(true))
        try await client.command(DaemonClient.profile(.ac, .moderate))
        try setTemperature(84)
        _ = await session.wait("back on Moderate for the renders") { $0.v2?.profile == .moderate && $0.v2?.keepAwake.enabled == true }
        for _ in 0..<160 {
            _ = session.status()
            try await Task.sleep(for: .milliseconds(50))
        }
        check("the max cooling event arrived once (events seen: \(session.seen))", session.notifications.count == 1)

        let rings = RingData(temps5s: RingFile.temps5s(), temps1m: RingFile.temps1m(), events: RingFile.events(), procs: RingFile.procs())
        let kinds = rings.events.compactMap(\.kind)
        check("temps-5s parses (\(rings.temps5s.count) records)", rings.temps5s.count > 30
            && rings.temps5s.contains(where: \.isManual) && rings.temps5s.contains(where: \.isMaxCooling)
            && rings.temps5s.allSatisfy { ($0.average ?? 50) > 40 && ($0.average ?? 50) < 110 && $0.profile < 5 })
        check("temps-1m parses (\(rings.temps1m.count) records)", rings.temps1m.count >= 3)
        check("events parse in order \(kinds)", rings.events.map(\.seq) == Array(1...UInt32(rings.events.count))
            && kinds.starts(with: [.profile, .manualOn, .maxCoolingOn, .manualOffMaxCooling, .maxCoolingOff, .manualOn, .manualOff, .profile]))
        check("manual_on carries the percent and profile its index", rings.events.first?.arg == UInt16(Profile.aggressive.index)
            && rings.events.dropFirst().first?.arg == 40)
        check("procs-1m parses (\(rings.procs.count) records)", rings.procs.count >= 3 && rings.procs.contains { !$0.entries.isEmpty })
        if let last = session.status() {
            let now = Date(timeIntervalSince1970: last.updated)
            let history = HistorySeries.make(range: .tenMinutes, now: now, rings: rings)
            let processes = ProcessSeries.make(range: .hour, now: now, rings: rings)
            check("History and Processes over time have data from the rings", history.hasData && history.maxCooling.count == 1
                && !history.manual.isEmpty && processes.hasData && processes.table.count >= 2)
        }
    }
}
