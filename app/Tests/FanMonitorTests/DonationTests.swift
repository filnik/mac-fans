import Foundation
import Testing
@testable import FanMonitor

private final class MemoryStore: PreferenceStore {
    var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

struct DonationPromptTests {
    private let start = Date(timeIntervalSince1970: 1_796_000_000)
    private let day: TimeInterval = 24 * 3600
    private let store = MemoryStore()

    private func at(_ days: Double) -> Date { start.addingTimeInterval(days * day) }

    @Test func `the first launch is recorded once and asks nothing before 7 days`() {
        let prompt = DonationPrompt(store: store, now: start)
        _ = DonationPrompt(store: store, now: at(3))
        #expect(prompt.firstLaunch == start)
        #expect(prompt.nextAsk == at(7))
        #expect(!prompt.shouldAsk(now: start))
        #expect(!prompt.shouldAsk(now: at(6.99)))
    }

    @Test func `asks at 7 days and keeps asking until answered`() {
        let prompt = DonationPrompt(store: store, now: start)
        #expect(prompt.shouldAsk(now: at(7)))
        #expect(prompt.shouldAsk(now: at(30)))
    }

    @Test func `not now waits 7 more days from the answer`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.notNow(now: at(9))
        #expect(!prompt.shouldAsk(now: at(9)))
        #expect(!prompt.shouldAsk(now: at(15.99)))
        #expect(prompt.shouldAsk(now: at(16)))
    }

    // (6 Dec) A donation used to mean never again, like Don't Ask Again: now it asks again after 182 days.
    @Test func `never never asks again and a later donation does not change that`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.never()
        #expect(!prompt.shouldAsk(now: at(7)))
        #expect(!prompt.shouldAsk(now: at(400)))
        #expect(!DonationPrompt(store: store, now: at(500)).shouldAsk(now: at(500)))
        // From Settings › About › Donations.
        prompt.donated(now: at(500))
        #expect(!prompt.shouldAsk(now: at(683)))
        #expect(!DonationPrompt(store: store, now: at(900)).shouldAsk(now: at(900)))
    }

    @Test func `a donation asks again after 182 days and not a day sooner`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.donated(now: at(7))
        #expect(prompt.nextAsk == at(189))
        // Six months ahead is no clock jump: the date stays where the donation put it.
        #expect(!prompt.shouldAsk(now: at(8)))
        #expect(prompt.nextAsk == at(189))
        #expect(!prompt.shouldAsk(now: at(188)))
        #expect(!DonationPrompt(store: store, now: at(188.99)).shouldAsk(now: at(188.99)))
        #expect(prompt.shouldAsk(now: at(189)))
        #expect(DonationPrompt(store: store, now: at(300)).shouldAsk(now: at(300)))
    }

    @Test func `each donation restarts the 182 days and a not now after one waits 7`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.donated(now: at(7))
        prompt.donated(now: at(100))
        #expect(!prompt.shouldAsk(now: at(281.99)))
        #expect(prompt.shouldAsk(now: at(282)))
        prompt.notNow(now: at(282))
        #expect(!prompt.shouldAsk(now: at(288.99)))
        #expect(prompt.shouldAsk(now: at(289)))
    }

    @Test func `a donation recorded by a version that never asked again asks 182 days after the first launch of this one`() {
        _ = DonationPrompt(store: store, now: start)
        store.values[DonationPrompt.Key.answer] = "donated"
        let updated = DonationPrompt(store: store, now: at(400))
        #expect(updated.nextAsk == at(582))
        #expect(!updated.shouldAsk(now: at(400)))
        // Later launches do not move the date.
        let later = DonationPrompt(store: store, now: at(500))
        #expect(later.nextAsk == at(582))
        #expect(!later.shouldAsk(now: at(581.99)))
        #expect(later.shouldAsk(now: at(582)))
    }

    @Test func `a clock set back after a donation asks 182 days later and not every time`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.donated(now: at(7))
        #expect(!prompt.shouldAsk(now: at(-365)))
        #expect(!prompt.shouldAsk(now: at(-184)))
        #expect(prompt.shouldAsk(now: at(-183)))
    }

    @Test func `a donation while the clock ran ahead is pulled back to 182 days`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.donated(now: at(1000))
        #expect(!prompt.shouldAsk(now: at(8)))
        #expect(prompt.nextAsk == at(190))
        #expect(!prompt.shouldAsk(now: at(189.99)))
        #expect(prompt.shouldAsk(now: at(190)))
    }

    @Test func `a clock set back a year asks 7 days later and not every time`() {
        let prompt = DonationPrompt(store: store, now: start)
        #expect(!prompt.shouldAsk(now: at(-365)))
        #expect(!prompt.shouldAsk(now: at(-360)))
        #expect(prompt.shouldAsk(now: at(-358)))
        prompt.notNow(now: at(-358))
        #expect(!prompt.shouldAsk(now: at(-357)))
    }

    @Test func `a first launch with the clock years ahead asks 7 days after the fix`() {
        let prompt = DonationPrompt(store: store, now: at(5 * 365))
        #expect(!prompt.shouldAsk(now: start))
        #expect(!prompt.shouldAsk(now: at(6)))
        #expect(prompt.shouldAsk(now: at(7)))
    }

    @Test func `a not now while the clock ran ahead is pulled back and not lost`() {
        let prompt = DonationPrompt(store: store, now: start)
        prompt.notNow(now: at(1000))
        #expect(!prompt.shouldAsk(now: at(8)))
        #expect(prompt.shouldAsk(now: at(15)))
    }

    @Test func `a missing or broken next date restarts the 7 days`() {
        let prompt = DonationPrompt(store: store, now: start)
        store.values[DonationPrompt.Key.nextAsk] = "garbage"
        #expect(!prompt.shouldAsk(now: at(10)))
        #expect(!prompt.shouldAsk(now: at(16)))
        #expect(prompt.shouldAsk(now: at(17)))
    }
}

@MainActor
struct DonationAskerTests {
    private let start = Date(timeIntervalSince1970: 1_796_000_000)
    private let week: TimeInterval = 7 * 24 * 3600
    private let store = MemoryStore()
    private let plain = MenuBarState(text: "84°", tone: .orange, warning: false, accessibilityLabel: "")

    private func makeAsker(opened: @escaping (URL) -> Void = { _ in }) -> DonationAsker {
        DonationAsker(prompt: DonationPrompt(store: store, now: start), open: opened)
    }

    @Test func `a quit dialog or max cooling waits for the next opening`() {
        let asker = makeAsker()
        let later = start.addingTimeInterval(week)
        asker.panelOpened(sheetOpen: true, menu: plain, now: later)
        #expect(!asker.showing)
        var red = plain
        red.tone = .red
        asker.panelOpened(sheetOpen: false, menu: red, now: later)
        #expect(!asker.showing)
        asker.panelOpened(sheetOpen: false, menu: plain, now: later)
        #expect(asker.showing)
    }

    @Test func `closing the panel unanswered counts as not now`() {
        let asker = makeAsker()
        let later = start.addingTimeInterval(week)
        asker.panelOpened(sheetOpen: false, menu: plain, now: later)
        asker.panelClosed(now: later)
        #expect(!asker.showing)
        asker.panelOpened(sheetOpen: false, menu: plain, now: later.addingTimeInterval(60))
        #expect(!asker.showing)
        asker.panelOpened(sheetOpen: false, menu: plain, now: later.addingTimeInterval(week))
        #expect(asker.showing)
    }

    @Test func `donate opens paypal once and asks again after 182 days`() {
        var opened: [URL] = []
        let asker = makeAsker { opened.append($0) }
        let later = start.addingTimeInterval(week)
        asker.panelOpened(sheetOpen: false, menu: plain, now: later)
        asker.answer(.donate, now: later)
        asker.panelClosed(now: later)
        #expect(opened == [URL(string: "https://paypal.me/screenunix/1EUR")!])
        asker.panelOpened(sheetOpen: false, menu: plain, now: later.addingTimeInterval(10 * week))
        #expect(!asker.showing)
        asker.panelOpened(sheetOpen: false, menu: plain, now: later.addingTimeInterval(26 * week))
        #expect(asker.showing)
    }

    @Test func `donating from Settings opens paypal and restarts the 182 days`() {
        var opened: [URL] = []
        let asker = makeAsker { opened.append($0) }
        // The popup is not showing: the button of Settings › About › Donations sends the same answer.
        asker.answer(.donate, now: start)
        #expect(opened == [DonationPrompt.url])
        asker.panelOpened(sheetOpen: false, menu: plain, now: start.addingTimeInterval(26 * week - 1))
        #expect(!asker.showing)
        asker.panelOpened(sheetOpen: false, menu: plain, now: start.addingTimeInterval(26 * week))
        #expect(asker.showing)
    }
}
