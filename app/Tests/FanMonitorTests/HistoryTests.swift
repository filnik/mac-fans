import Foundation
import Testing
@testable import FanMonitor

struct HistoryTests {
    private func sample(at seconds: TimeInterval) -> HistorySample {
        HistorySample(time: Date(timeIntervalSince1970: seconds), average: 80, reading: 81, fans: [4000, 4000], level: 3)
    }

    @Test func repeatedTicksInTheSameSecondKeepTheLatestReading() {
        var history = History()
        for i in 0..<900 {
            history.append(sample(at: 100 + Double(i) / 1000))
        }
        #expect(history.samples.count == 1)
        #expect(history.samples.last?.time == sample(at: 100.899).time)
    }

    @Test func `keeps the last ten minutes and drops what is older`() {
        var history = History()
        for seconds in stride(from: 0.0, through: 900, by: 5) { history.append(sample(at: seconds)) }
        #expect(history.samples.first?.time == Date(timeIntervalSince1970: 300))
        #expect(history.samples.last?.time == Date(timeIntervalSince1970: 900))
        #expect(history.samples.count == 121)
    }

    @Test func `drops samples from the future when the clock goes back`() {
        var history = History()
        history.append(sample(at: 1000))
        history.append(sample(at: 500))
        #expect(history.samples.map(\.time.timeIntervalSince1970) == [500])
    }

    @Test func `finds the sample nearest to a moment`() {
        var history = History()
        for seconds in [0.0, 5, 10] { history.append(sample(at: seconds)) }
        #expect(history.nearest(to: Date(timeIntervalSince1970: 6.4))?.time == Date(timeIntervalSince1970: 5))
        #expect(History().nearest(to: .now) == nil)
    }
}
