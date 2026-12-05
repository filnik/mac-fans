import AppKit
import Observation

/// Values kept between launches: UserDefaults, or a dictionary in the tests.
protocol PreferenceStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: PreferenceStore {}

/// When to ask for 1 €: 7 days after the first launch, again 7 days after each Not Now, never after Donate or
/// Don't Ask Again.
struct DonationPrompt {
    static let interval: TimeInterval = 7 * 24 * 3600
    static let url = URL(string: "https://paypal.me/screenunix/1EUR")!
    enum Key {
        static let firstLaunch = "donationFirstLaunch", nextAsk = "donationNextAsk", answer = "donationAnswer"
    }

    let store: any PreferenceStore

    /// Records the first launch, once.
    init(store: any PreferenceStore = UserDefaults.standard, now: Date = .now) {
        self.store = store
        guard !(store.object(forKey: Key.firstLaunch) is Date) else { return }
        store.set(now, forKey: Key.firstLaunch)
        store.set(now.addingTimeInterval(Self.interval), forKey: Key.nextAsk)
    }

    var firstLaunch: Date? { store.object(forKey: Key.firstLaunch) as? Date }
    var nextAsk: Date? { store.object(forKey: Key.nextAsk) as? Date }

    func shouldAsk(now: Date) -> Bool {
        guard store.object(forKey: Key.answer) == nil else { return false }
        let latest = now.addingTimeInterval(Self.interval)
        // Missing, or more than 7 days ahead: the clock went back, or ran ahead when the date was saved.
        guard let next = nextAsk, next <= latest else {
            store.set(latest, forKey: Key.nextAsk)
            return false
        }
        return now >= next
    }

    func notNow(now: Date) { store.set(now.addingTimeInterval(Self.interval), forKey: Key.nextAsk) }
    func never() { store.set("never", forKey: Key.answer) }
    func donated() { store.set("donated", forKey: Key.answer) }
}

enum DonationChoice: Sendable { case donate, notNow, never }

/// The donation sheet of the panel: asked at most once per opening, never over the Quit dialog or max cooling.
@MainActor
@Observable
final class DonationAsker {
    private(set) var showing = false
    @ObservationIgnored private let prompt: DonationPrompt
    @ObservationIgnored private let open: (URL) -> Void

    init(prompt: DonationPrompt = DonationPrompt(), open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        (self.prompt, self.open) = (prompt, open)
    }

    func panelOpened(sheetOpen: Bool, menu: MenuBarState, now: Date = .now) {
        showing = !sheetOpen && menu.tone != .red && prompt.shouldAsk(now: now)
    }

    /// Closing the panel without an answer counts as Not Now.
    func panelClosed(now: Date = .now) {
        if showing { answer(.notNow, now: now) }
    }

    func answer(_ choice: DonationChoice, now: Date = .now) {
        showing = false
        switch choice {
        case .donate:
            prompt.donated()
            open(DonationPrompt.url)
        case .notNow: prompt.notNow(now: now)
        case .never: prompt.never()
        }
    }
}
