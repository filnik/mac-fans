import Foundation
import Testing
@testable import FanMonitor

/// The app-side findings of the final code review.
struct FinalReviewTests {
    @Test func `a pid reused after the sample the list comes from is not captured for Quit`() async throws {
        let json = #"{"updated": 1764000100.0, "interval": 5.0, "total_watts": 1, "processes": [{"pid": 812, "uid": 501, "name": "java", "path": "/usr/bin/java", "hint": "", "watts": 1, "cpu": 1, "memory": 1}]}"#
        let daemon = try FakeDaemon { _ in json }
        let entry = try #require(try await DaemonClient(path: daemon.path).processes().processes.first)
        let listed = ProcessIdentity(startSeconds: 1_764_000_000, startMicroseconds: 0, uid: 501, name: "java")
        let reused = ProcessIdentity(startSeconds: 1_764_000_130, startMicroseconds: 0, uid: 501, name: "java")
        #expect(ProcessIdentity.capture(of: entry) { _ in listed } == listed)
        #expect(ProcessIdentity.capture(of: entry) { _ in reused } == nil)
    }

    @Test func `absurd numbers in fancurve's files neither stop the app nor stretch the History`() {
        #expect(Format.clock(1e300) == "16666666:40" && Format.countdown(-.infinity) == "0:00")
        #expect(Format.degrees(1e12) == "1000000000" && Format.rpm(.nan) == "0" && Format.duration(1e300) == "1000000000 s")
        let ring = RingBuilder.temps([RingBuilder.temp(1000, average: 1e12, rpm: (1e12, 2500))], capacity: 4)
        let record = RingFile.temps(ring, magic: "FT5S").first
        #expect(record?.average == nil && record?.fans == [20_000, 2500])
    }

    @Test func `a ring file with bytes past its records is not read and a file past the limit not at all`() throws {
        let ring = RingBuilder.temps([RingBuilder.temp(1000)], capacity: 4)
        #expect(RingFile.temps(ring, magic: "FT5S").count == 1)
        #expect(RingFile.temps(ring + Data(count: 48), magic: "FT5S").isEmpty)
        let file = NSTemporaryDirectory() + "fc-\(UUID().uuidString.prefix(8)).ring"
        defer { unlink(file) }
        try ring.write(to: URL(fileURLWithPath: file))
        #expect(DaemonFile.read(file, limit: ring.count) == ring)
        #expect(DaemonFile.read(file, limit: ring.count - 1) == nil)
        #expect(DaemonFile.read(file + ".missing", limit: 1 << 20) == nil)
    }

    @Test func `a reply that trickles in stops at the time limit`() throws {
        let daemon = try FakeDaemon(drip: 0.05) { _ in String(repeating: "x", count: 200) }
        let start = ContinuousClock.now
        // The request was read and the reply is on its way: late, not "nobody listening" as it used to say.
        #expect(throws: DaemonClient.Failure.lateReply) {
            try DaemonClient.exchange(path: daemon.path, line: "procs", limit: .milliseconds(500))
        }
        // The whole reply would take 10 s to trickle in.
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test func `a status from the future is not current`() {
        let now = Samples.now.timeIntervalSince1970
        #expect(Samples.status(["updated": now + 2]) != nil)
        #expect(Samples.status(["updated": now + 3600]) == nil)
        #expect(Samples.status(["updated": 1e300]) == nil)
    }

    @Test func `energy counts the time each record covers`() {
        func record(_ time: Double) -> ProcRecord {
            ProcRecord(time: time, otherWatts: 0, totalWatts: 60, entries: [ProcRecord.Entry(name: "p", watts: 60, cpu: 0, memoryMB: 0, count: 1)])
        }
        // The second record closes 63 s after the first; a sleep lies before the third, which counts as one minute.
        let records = [record(9000), record(9063), record(20_000)]
        #expect(abs(ProcessRanking.usage(records)[0].energyWh - 3.05) < 1e-9)
        let series = ProcessSeries.make(range: .day, now: Date(timeIntervalSince1970: 20_010), rings: RingData(procs: records))
        #expect(abs(series.totalWh - 3.05) < 1e-9)
    }

    private func appleProfile(_ profile: Profile, energy: [String: Any]) -> PanelModel {
        PanelModel.make(
            status: Samples.status(Samples.v2([
                "profile": profile.rawValue, "profile_ac": profile.rawValue, "curve": NSNull(), "reason": "apple", "level": 0,
                "curve_level": 0, "target_rpm": 0, "energy_mode": energy,
            ])),
            smc: Samples.smc(manual: false), fallbackCurve: .standard, now: Samples.now)
    }

    @Test func `the card says an energy mode is on only when macOS applied it`() {
        #expect(appleProfile(.apple, energy: ["ac": 2, "battery": 0, "error": NSNull()]).card.detail.hasPrefix("High Power Mode is on."))
        let refused = appleProfile(.apple, energy: ["ac": 0, "battery": 0, "error": "powermode 2 not in effect on ac"])
        // (9 Dec 2026) Moderate on each fan's limits (the sample's 5,349 and 5,777): both reach 4,000 rpm, so one speed
        #expect(refused.card.detail == "This profile leaves them to macOS. Moderate would run them at 4,000 rpm.")
        #expect(refused.profile.text == "macOS did not apply the energy mode.")
        let lowRefused = appleProfile(.apple, energy: ["ac": 0, "battery": 0, "error": "pmset timed out"])
        #expect(lowRefused.card.detail.hasPrefix("This profile leaves them to macOS."))
        // An error about the battery leaves alone the power adapter's mode, which is on.
        let other = appleProfile(.apple, energy: ["ac": 2, "battery": 0, "error": "powermode 1 not in effect on battery"])
        #expect(other.card.detail.hasPrefix("High Power Mode is on."))
    }

    @Test func `a fan write that failed at the safety maximum is not shown as full speed`() {
        let failed = [["by_apple": false, "error": true], ["by_apple": false, "error": true]]
        func model(_ reason: String) -> PanelModel {
            let status = Samples.status(Samples.v2(["reason": reason, "level": 6, "curve_level": 6, "target_rpm": -1, "fans": failed]))
            return PanelModel.make(status: status, smc: Samples.smc(manual: false, rpm: 2000), fallbackCurve: .standard, now: Samples.now)
        }
        #expect(model("emergency").card.title == "Max cooling: fan write failed")
        #expect(model("emergency").fans.map(\.detail) == ["write failed", "write failed"])
        #expect(model("sensors").card.title == "Sensors not answering: fan write failed")
    }

    @Test func `a watermark from before the daemon lost its events does not hold back new ones`() {
        var notifier = EventNotifier(notified: 1234)
        #expect(notifier.manualEnded(by: StatusV2.Event(seq: 3, type: "profile", time: 30), ring: { [] }) == nil)
        #expect(notifier.manualEnded(by: StatusV2.Event(seq: 4, type: StatusV2.Event.manualOffMaxCooling, time: 40), ring: { [] }) == 40)
        #expect(notifier.notified == 4)
    }
}
