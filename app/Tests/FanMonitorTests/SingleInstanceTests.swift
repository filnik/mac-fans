import Foundation
import Testing
@testable import FanMonitor

/// Which copy of the app stays when two start: the one that was there first.
struct SingleInstanceTests {
    private let id = "dev.neednerd.fanmonitor"
    private let start = Date(timeIntervalSince1970: 1_796_000_000)

    private func copy(_ pid: pid_t, _ bundleID: String?, after seconds: TimeInterval) -> SingleInstance.Copy {
        SingleInstance.Copy(pid: pid, bundleID: bundleID, launched: start.addingTimeInterval(seconds))
    }

    @Test func `alone the app sees only its own pid and stays`() {
        let own = copy(200, id, after: 10)
        #expect(SingleInstance.earlier(than: own, among: [own]) == nil)
    }

    @Test func `a copy that started earlier makes the new one give way and not the other way round`() {
        let installed = copy(100, id, after: 0), dev = copy(200, id, after: 10)
        #expect(SingleInstance.earlier(than: dev, among: [installed, dev]) == installed)
        #expect(SingleInstance.earlier(than: installed, among: [installed, dev]) == nil)
    }

    @Test func `another bundle id or no bundle id never counts`() {
        let own = copy(200, id, after: 10)
        #expect(SingleInstance.earlier(than: own, among: [copy(100, "dev.example.other", after: 0), own]) == nil)
        #expect(SingleInstance.earlier(than: copy(300, nil, after: 10), among: [copy(100, nil, after: 0)]) == nil)
    }

    @Test func `two copies never both give way, with or without launch dates`() {
        let dates: [TimeInterval?] = [nil, 0, 5]
        for a in dates {
            for b in dates {
                let first = SingleInstance.Copy(pid: 100, bundleID: id, launched: a.map { start.addingTimeInterval($0) })
                let second = SingleInstance.Copy(pid: 200, bundleID: id, launched: b.map { start.addingTimeInterval($0) })
                let both = [first, second]
                let firstYields = SingleInstance.earlier(than: first, among: both) != nil
                let secondYields = SingleInstance.earlier(than: second, among: both) != nil
                #expect(firstYields != secondYields, "dates \(String(describing: a)) and \(String(describing: b))")
            }
        }
    }

    @Test func `the kernel knows when this process started, for copies Launch Services has no date for`() {
        let started = SingleInstance.startTime(of: getpid())
        #expect(started.map { $0 <= Date() && $0 > Date().addingTimeInterval(-86_400) } == true)
    }

    @Test func `two copies launched together keep the lower pid and the oldest of several`() {
        let low = copy(100, id, after: 5), high = copy(200, id, after: 5), oldest = copy(300, id, after: 0)
        #expect(SingleInstance.earlier(than: high, among: [low, high]) == low)
        #expect(SingleInstance.earlier(than: low, among: [low, high]) == nil)
        #expect(SingleInstance.earlier(than: high, among: [low, high, oldest]) == oldest)
    }
}
