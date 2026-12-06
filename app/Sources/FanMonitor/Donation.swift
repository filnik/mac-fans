import AppKit
import Observation

/// Values kept between launches: UserDefaults, or a dictionary in the tests.
protocol PreferenceStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: PreferenceStore {}

/// When to ask for 1 €: 7 days after the first launch, again 7 days after each Not Now and 182 days after each
/// donation, never after Don't Ask Again.
struct DonationPrompt {
    static let interval: TimeInterval = 7 * 24 * 3600
    static let afterDonation: TimeInterval = 182 * 24 * 3600
    static let url = URL(string: "https://paypal.me/screenunix/1EUR")!
    enum Key {
        static let firstLaunch = "donationFirstLaunch", nextAsk = "donationNextAsk", answer = "donationAnswer"
    }
    /// `donationAnswer`: absent while the wait is 7 days. `donatedForGood` is what the versions that never asked again
    /// after a donation wrote.
    enum Answer {
        static let never = "never", donor = "donor", donatedForGood = "donated"
    }

    let store: any PreferenceStore

    /// Records the first launch, once.
    init(store: any PreferenceStore = UserDefaults.standard, now: Date = .now) {
        self.store = store
        // A donation from a version that never asked again: 182 days from the first launch of this one.
        if store.object(forKey: Key.answer) as? String == Answer.donatedForGood { donated(now: now) }
        guard !(store.object(forKey: Key.firstLaunch) is Date) else { return }
        store.set(now, forKey: Key.firstLaunch)
        store.set(now.addingTimeInterval(Self.interval), forKey: Key.nextAsk)
    }

    var firstLaunch: Date? { store.object(forKey: Key.firstLaunch) as? Date }
    var nextAsk: Date? { store.object(forKey: Key.nextAsk) as? Date }

    func shouldAsk(now: Date) -> Bool {
        let answer = store.object(forKey: Key.answer)
        guard answer == nil || answer as? String == Answer.donor else { return false }
        let latest = now.addingTimeInterval(answer == nil ? Self.interval : Self.afterDonation)
        // Missing, or further ahead than its wait (7 days, 182 after a donation): the clock went back, or ran ahead
        // when the date was saved.
        guard let next = nextAsk, next <= latest else {
            store.set(latest, forKey: Key.nextAsk)
            return false
        }
        return now >= next
    }

    func notNow(now: Date) {
        store.set(nil, forKey: Key.answer)
        store.set(now.addingTimeInterval(Self.interval), forKey: Key.nextAsk)
    }

    func never() { store.set(Answer.never, forKey: Key.answer) }

    /// From the popup or from Settings › About › Donations. Don't Ask Again stays: a donation after it asks nothing later.
    func donated(now: Date) {
        guard store.object(forKey: Key.answer) as? String != Answer.never else { return }
        store.set(Answer.donor, forKey: Key.answer)
        store.set(now.addingTimeInterval(Self.afterDonation), forKey: Key.nextAsk)
    }
}

enum DonationChoice: Sendable { case donate, notNow, never }

/// The donation sheet of the panel: asked at most once per opening, never over the Quit dialog or max cooling, and
/// not while the user is busy (`UserBusy`): it waits for the next opening.
@MainActor
@Observable
final class DonationAsker {
    private(set) var showing = false
    @ObservationIgnored private let prompt: DonationPrompt
    @ObservationIgnored private let open: (URL) -> Void

    init(prompt: DonationPrompt = DonationPrompt(), open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        (self.prompt, self.open) = (prompt, open)
    }

    func panelOpened(sheetOpen: Bool, menu: MenuBarState, now: Date = .now, busy: @autoclosure () -> Bool = false) {
        showing = !sheetOpen && menu.tone != .red && prompt.shouldAsk(now: now) && !busy()
    }

    /// Closing the panel without an answer counts as Not Now.
    func panelClosed(now: Date = .now) {
        if showing { answer(.notNow, now: now) }
    }

    func answer(_ choice: DonationChoice, now: Date = .now) {
        showing = false
        switch choice {
        case .donate:
            prompt.donated(now: now)
            open(DonationPrompt.url)
        case .notNow: prompt.notNow(now: now)
        case .never: prompt.never()
        }
    }
}
