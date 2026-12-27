import Foundation
import UserNotifications

/// Decides when the status file's event means a "Max cooling on" notification: once per new `seq`.
struct EventNotifier: Sendable {
    private(set) var lastSeq: Int?
    /// The `seq` of the last notification, kept across launches: the daemon numbers on after a restart and shows
    /// its last event again.
    var notified: Int?

    static let defaultsKey = "lastNotifiedEventSeq"

    /// The time max cooling turned manual mode off, when that is news. The first event seen only sets the baseline.
    /// `ring` is asked only when the status file skipped events, which keeps just the last one.
    mutating func manualEnded(by event: StatusV2.Event?, ring: () -> [EventRecord]) -> Double? {
        guard let event else { return nil }
        guard let seen = lastSeq else {
            lastSeq = event.seq
            // Below what was notified before this launch: the daemon lost its events meanwhile and counts from zero.
            if event.seq < notified ?? 0 { notified = nil }
            return nil
        }
        guard event.seq != seen else { return nil }
        lastSeq = event.seq
        // The daemon counts from zero again only when it lost its events: forget what was notified.
        if event.seq < seen { notified = nil }
        var found: (seq: Int, time: Double)?
        if event.type == StatusV2.Event.manualOffMaxCooling {
            found = (event.seq, event.time)
        } else if event.seq > seen + 1 {
            // Events are in the ring before the status shows them.
            found = ring().last { $0.kind == .manualOffMaxCooling && Int($0.seq) > seen && Int($0.seq) <= event.seq }
                .map { (Int($0.seq), $0.time) }
        }
        guard let found, found.seq > notified ?? -1 else { return nil }
        notified = found.seq
        return found.time
    }
}

/// "Max cooling on" is posted at the second reading in a row that shows it: the status with the event, then the next
/// one fancurve writes.
struct MaxCoolingGate: Sendable {
    private var streak = Streak()
    private var waiting = false
    private var counted: Double?

    /// `updated`: the status's own time; the same status read twice is one reading.
    mutating func reading(event: Bool, maximum: Bool, updated: Double?) -> Bool {
        if event { waiting = true }
        guard waiting, event || updated != counted else { return false }
        counted = updated
        let news = streak.reading(maximum)
        if news || !maximum { (waiting, streak) = (false, Streak()) }
        return news
    }
}

enum MaxCoolingNotice {
    static var title: String { String(localized: "Max cooling on", comment: "Notification title") }

    /// What the panel's card says too (`FancurveStatus.whoHasFans`): at full speed, unless the fans stay with Apple (a
    /// fan's limits look wrong) or nobody drives one. Never "full speed" when they aren't, and never the profile taking
    /// over while the fans are held at their maximum: that lasts until macOS can take them back, not until it cools.
    static func body(profile: Profile, fansBy: FancurveStatus.FansBy? = nil) -> String {
        switch fansBy {
        case .maxHeld:
            String(localized: "The chip is working hard, so the fans are at full speed and manual mode is off. They stay there until macOS can take them back.",
                   comment: "Notification: max cooling while fancurve holds the fans at their maximum (Ftst stuck)")
        case .limits:
            String(localized: "The chip is working hard, so manual mode is off. The fans stay with Apple: a fan’s limits look wrong.",
                   comment: "Notification: max cooling, but fancurve can't drive the fans")
        case .nobody:
            String(localized: "The chip is working hard, so manual mode is off. No one is driving the fans: macOS can’t take them back. Restart the Mac if this lasts.",
                   comment: "Notification: max cooling, and a fan nobody drives")
        case .macos, nil:
            String(localized: "The chip is working hard, so the fans are at full speed and manual mode is off. \(profile.name) takes over once it cools.")
        }
    }

    /// UNUserNotificationCenter needs a bundle: there is none under `swift run` or the tests.
    fileprivate static var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    static func requestPermission(onResult: @escaping @Sendable () -> Void = {}) {
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in onResult() }
    }

    static func post(profile: Profile, fansBy: FancurveStatus.FansBy?) { post(title: title, body: body(profile: profile, fansBy: fansBy)) }

    /// The app's other notices go the same way: the memory guard's.
    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center?.add(UNNotificationRequest(identifier: nextIdentifier(), content: content, trigger: nil))
    }

    /// At most `kept` of these notices stay in Notification Center. The identifiers go round, so a new notice replaces
    /// the oldest delivered one that has the same identifier.
    static let kept = 10
    static let slotKey = "noticeSlot"

    static func nextIdentifier(_ defaults: UserDefaults = .standard) -> String {
        let slot = (defaults.integer(forKey: slotKey) % kept + kept) % kept
        defaults.set((slot + 1) % kept, forKey: slotKey)
        return "notice-\(slot)"
    }
}

/// The same question as the card in the panel ("Google Chrome is using the microphone"), with the two answers as
/// buttons. How long it stays on screen is the user's alert style for Fan Monitor in System Settings › Notifications:
/// the badge and the card in the panel wait in any case.
enum CallNotice {
    static let category = "call"
    static let accept = "call.quiet"
    static let decline = "call.not-now"
    /// The question at the end of a call: only Stay Quiet, since doing nothing goes back to normal.
    static let endCategory = "call-end"
    static let stay = "call.stay"
    /// Both questions share it: one replaces the other, and `withdraw` takes back either.
    private static let identifier = "call"

    /// Once at launch: the buttons belong to the categories, the calls' and the update's.
    static func register() {
        let actions = [
            UNNotificationAction(identifier: accept, title: CallCard.accept, options: []),
            UNNotificationAction(identifier: decline, title: CallCard.decline, options: []),
        ]
        let stayAction = UNNotificationAction(identifier: stay, title: CallCard.stay, options: [])
        MaxCoolingNotice.center?.setNotificationCategories([
            UNNotificationCategory(identifier: category, actions: actions, intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: endCategory, actions: [stayAction], intentIdentifiers: [], options: []),
            UpdatedNotice.notificationCategory,
            LidGuardNotice.notificationCategory,
        ])
    }

    /// "The call seems over", saying when everything goes back by itself.
    static func postEnd(seconds: Int) {
        let content = UNMutableNotificationContent()
        content.title = CallCard.endTitle
        content.body = CallCard.backToNormal(in: seconds)
        content.categoryIdentifier = endCategory
        MaxCoolingNotice.center?.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    static func post(app: String?) {
        let content = UNMutableNotificationContent()
        content.title = CallCard(app: app).title
        content.body = CallCard.question
        content.categoryIdentifier = category
        MaxCoolingNotice.center?.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    static func withdraw() {
        MaxCoolingNotice.center?.removePendingNotificationRequests(withIdentifiers: [identifier])
        MaxCoolingNotice.center?.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    /// What a click on the notification means: true "Quiet Fans", false "Not Now", nil for the notification itself.
    static func answer(action: String) -> Bool? { action == accept ? true : action == decline ? false : nil }
}

/// "The charger isn't enough" or "gives no power", once per plug-in after 2 minutes of it (`Charger.Alert`). A click opens the Battery tab.
enum ChargerNotice {
    static let category = "charger"
    private static let identifier = "charger"

    static func post(_ notice: Charger.Notice) {
        let content = UNMutableNotificationContent()
        content.title = notice.advice == nil ? Charger.Words.noPowerTitle : Charger.Words.title
        content.body = Charger.Words.notice(notice)
        content.sound = .default
        content.categoryIdentifier = category
        MaxCoolingNotice.center?.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}

/// "Fan Monitor updated", once after an update Sparkle installed by itself (`UpdateNotice` decides when).
enum UpdatedNotice {
    static let category = "update"
    static let dontShow = "update.never"
    private static let identifier = "update"

    static var title: String { String(localized: "Fan Monitor updated", comment: "Notification title, after an automatic update") }

    static func body(version: String) -> String { String(localized: "Version \(version) is installed.") }

    static var notificationCategory: UNNotificationCategory {
        let never = UNNotificationAction(
            identifier: dontShow, title: String(localized: "Don’t Show Again", comment: "Button of the notification after an automatic update"),
            options: [])
        return UNNotificationCategory(identifier: category, actions: [never], intentIdentifiers: [], options: [])
    }

    static func post(version: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body(version: version)
        content.categoryIdentifier = category
        MaxCoolingNotice.center?.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}

enum LidNotice {
    static let shutdownKey = "lastNotifiedLidShutdown"

    static func lowPower() {
        MaxCoolingNotice.post(title: String(localized: "Low Power on: the closed Mac is hot"),
                              body: String(localized: "Open the lid to help the Mac cool."))
    }

    /// The sleep to tell about now. It waits for the lid to be no longer closed: one notification after a night of DarkWakes.
    static func sleepToTell(_ v2: StatusV2, told: Double, now: Date) -> Double? {
        guard v2.lid?.closed != true, let lid = v2.lidAwake, lid.sleptForHeat == true,
              let slept = lid.recentSleep(at: now), slept > told,
              v2.lidGuard?.acted?.describesSleep(at: slept, wokeAt: lid.wokeAt) != true else { return nil }
        return slept
    }

    static var sleptTitle: String { String(localized: "Put to sleep: the closed Mac got too hot") }

    static func sleptBody(at time: Double) -> String { LidWords.slept(at: time) }
    static func slept(at time: Double) { MaxCoolingNotice.post(title: sleptTitle, body: sleptBody(at: time)) }

    static let bootedAt: Double? = {
        var boot = timeval()
        var size = MemoryLayout.size(ofValue: boot)
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else { return nil }
        return Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000
    }()

    static func markShutdownSeen(_ request: StatusV2.LidTrip?, bootedAt: Double?, defaults: UserDefaults) -> Bool {
        // The app can relaunch while the same system is still running and the shutdown helper is retrying.
        guard let request, let bootedAt, request.time < bootedAt,
              request.time > defaults.double(forKey: shutdownKey) else { return false }
        defaults.set(request.time, forKey: shutdownKey)
        return true
    }

    static func shutdown() {
        MaxCoolingNotice.post(title: String(localized: "Fan Monitor requested a shutdown"),
                              body: String(localized: "The closed Mac got too hot and could not sleep."))
    }
}

/// "Low Power on: the closed Mac is hot", once per closing: with an external display L1 ends when the Mac cools and can
/// come back at every peak.
struct LidLowPowerNotices {
    private var told = false

    /// The trip to tell about now, newer than `last`.
    mutating func update(_ v2: StatusV2, last: Double) -> Double? {
        guard let lid = v2.lidAwake, lid.regime else { told = false; return nil }
        guard !told, lid.level == 1, v2.energyMode?.ac == 1, let trip = lid.trip, trip.time > last,
              v2.lidGuard?.acted?.time != trip.time else { return nil }
        told = true
        return trip.time
    }
}

/// A single outstanding question. Remember the last question even if it ended before it could be posted.
struct LidGuardQuestions {
    enum Change: Equatable { case post(Double), withdraw }
    static let defaultsKey = "lastNotifiedLidGuardQuestion"
    var lastHandled: Double?
    private var observed: Double?
    private var showing: Double?
    private var reconciled = false

    // Written out: before Swift 6.4 the private properties make the memberwise init private.
    init(lastHandled: Double? = nil) { self.lastHandled = lastHandled }

    static func question(in v2: StatusV2?) -> Double? {
        guard v2?.lidGuard?.state == .asking else { return nil }
        return answerable(in: v2)
    }

    static func answerable(in v2: StatusV2?) -> Double? {
        guard let guardStatus = v2?.lidGuard, guardStatus.enabled, !guardStatus.held, v2?.lid?.closed != false,
              guardStatus.state == .asking || guardStatus.state == .lowPower else { return nil }
        return guardStatus.askingSince
    }

    mutating func update(question: Double?, allowed: Bool?) -> Change? {
        if let question {
            observed = question
            if allowed == nil { return nil }
        } else if let observed {
            lastHandled = observed
            self.observed = nil
        }
        guard let question, allowed == true else {
            defer { reconciled = true; showing = nil }
            return !reconciled || showing != nil ? .withdraw : nil
        }
        reconciled = true
        showing = question
        guard lastHandled != question else { return nil }
        lastHandled = question
        return .post(question)
    }

    /// The action can arrive before the first tick of a newly launched app.
    mutating func finish(_ question: Double) -> Bool {
        guard showing == question || (!reconciled && lastHandled == question) else { return false }
        lastHandled = question
        showing = nil
        reconciled = true
        return true
    }
}

enum LidGuardNotice {
    static let category = "lid-guard"
    private static let keep = "lid-guard.keep"
    private static let sleep = "lid-guard.sleep"
    static let questionKey = "asking_since"

    struct Delivery {
        var permission: (@escaping @Sendable (Bool) -> Void) -> Void
        var apply: (LidGuardQuestions.Change) -> Void

        static var live: Self {
            Self(permission: LidGuardNotice.permission, apply: { change in
                switch change {
                case .post(let question): LidGuardNotice.post(question: question)
                case .withdraw: LidGuardNotice.withdraw()
                }
            })
        }
    }

    static var title: String { String(localized: "The closed Mac is getting hot") }
    static var body: String {
        String(localized: "Another app is keeping it awake. With no answer, Fan Monitor turns on Low Power in 20 seconds.")
    }

    static var notificationCategory: UNNotificationCategory {
        UNNotificationCategory(identifier: category, actions: [
            UNNotificationAction(identifier: keep, title: String(localized: "Keep Awake"), options: []),
            UNNotificationAction(identifier: sleep, title: String(localized: "Let It Sleep"), options: []),
        ], intentIdentifiers: [], options: [])
    }

    static func answer(action: String) -> DaemonClient.LidGuardAnswer? {
        switch action {
        case keep: .keep
        case sleep: .sleep
        default: nil
        }
    }

    static func sendAnswer(_ answer: DaemonClient.LidGuardAnswer, command: (String) async throws -> Void) async throws {
        do { try await command(DaemonClient.lidGuardAnswer(answer)) }
        catch DaemonClient.Failure.refused("not asking") {}
    }

    static func permission(_ result: @escaping @Sendable (Bool) -> Void) {
        guard let center = MaxCoolingNotice.center else { return result(false) }
        center.getNotificationSettings { settings in
            result(settings.authorizationStatus == .authorized)
        }
    }

    static func post(question: Double) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        content.sound = .default
        content.userInfo = [questionKey: question]
        MaxCoolingNotice.center?.add(UNNotificationRequest(identifier: category, content: content, trigger: nil))
    }

    static func withdraw() {
        MaxCoolingNotice.center?.removePendingNotificationRequests(withIdentifiers: [category])
        MaxCoolingNotice.center?.removeDeliveredNotifications(withIdentifiers: [category])
    }

    static func acted(_ event: StatusV2.LidGuard.Acted) {
        let title: String
        switch event.action {
        case .lowPower where event.lowPower: title = String(localized: "Fan Monitor turned on Low Power")
        case .sleep where event.wokeAt != nil: title = LidNotice.sleptTitle
        default: return
        }
        MaxCoolingNotice.post(title: title, body: LidGuardWords.acted(event))
    }

    /// The guard handles a sleep even when a service also reports the same sleep through the ladder's field.
    static func actedToTell(_ v2: StatusV2, now: Date, defaults: UserDefaults) -> StatusV2.LidGuard.Acted? {
        // An unconfirmed Low Power request is not yet a reportable intervention and must not consume its timestamp.
        guard let event = v2.lidGuard?.acted, event.isRecent(at: now) else { return nil }
        // Requests can end without a sleep. Shutdowns are told only from the durable record on the next boot.
        guard event.action == .lowPower || (event.action == .sleep && event.wokeAt != nil && v2.lid?.closed != true) else {
            return nil
        }
        let key = "lastNotifiedLidGuard-\(event.action.rawValue)"
        guard defaults.double(forKey: key) != event.time else { return nil }
        defaults.set(event.time, forKey: key)
        return event
    }
}
