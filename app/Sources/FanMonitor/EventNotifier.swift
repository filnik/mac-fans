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

enum MaxCoolingNotice {
    static let title = "Max cooling on"

    static func body(profile: Profile) -> String {
        "The chip is working hard, so the fans are at full speed and manual mode is off. \(profile.name) takes over once it cools."
    }

    /// UNUserNotificationCenter needs a bundle: there is none under `swift run` or the tests.
    private static var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    static func requestPermission() {
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(profile: Profile) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body(profile: profile)
        content.sound = .default
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
