import AppKit
import IOKit.pwr_mgt

/// Stats' rule for its notifications (Kit/module/notifications.swift, `checkDouble`; MIT License, Copyright © 2023
/// Serhiy Mytrovtsiy): a condition is news once it has held for two readings in a row, and again only after it stopped.
struct Streak: Sendable, Equatable {
    var needed = 2
    private var count = 0
    private var told = false

    /// True at the reading that makes the condition news.
    mutating func reading(_ holds: Bool) -> Bool {
        guard holds else {
            (count, told) = (0, false)
            return false
        }
        guard !told else { return false }
        count += 1
        guard count >= max(1, needed) else { return false }
        (count, told) = (0, true)
        return true
    }
}

/// Whether the user is in the middle of something a prompt should not interrupt. After Stats' `UserContext`
/// (Kit/helpers.swift; MIT License, Copyright © 2020 Serhiy Mytrovtsiy).
enum UserBusy {
    /// A Focus is on. macOS tells an app only through INFocusStatusCenter, which takes an entitlement and asks the
    /// user, so this reads what Stats reads: the Focus assertions, a file only an app with Full Disk Access can open
    /// (nothing is asked: without it the file is not there to read), then Control Center's Focus item in the menu bar.
    static func focusOn() -> Bool {
        focusOn(
            assertions: FileManager.default.contents(atPath: NSHomeDirectory() + "/Library/DoNotDisturb/DB/Assertions.json"),
            menuBarItem: CFPreferencesCopyAppValue("NSStatusItem Visible FocusModes" as CFString, "com.apple.controlcenter" as CFString) as? Bool)
    }

    static func focusOn(assertions: Data?, menuBarItem: Bool?) -> Bool {
        guard let assertions else { return menuBarItem ?? false }
        guard let json = try? JSONSerialization.jsonObject(with: assertions) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else { return false }
        return list.contains { ($0["storeAssertionRecords"] as? [[String: Any]])?.isEmpty == false }
    }

    /// An app keeps the display on: a video call, a presentation, a film. Not this app: its own Keep awake may hold it.
    static func displayHeld() -> Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let held = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return false
        }
        return displayHeld(byProcess: Dictionary(uniqueKeysWithValues: held.map { ($0.key.int32Value, $0.value) }), except: getpid())
    }

    /// The assertions of every process but `pid`, as `IOPMCopyAssertionsByProcess` lists them.
    static func displayHeld(byProcess: [Int32: [[String: Any]]], except pid: Int32) -> Bool {
        var held: [String: Int] = [:]
        for (owner, list) in byProcess where owner != pid {
            for assertion in list {
                guard let type = assertion[kIOPMAssertionTypeKey as String] as? String,
                      (assertion[kIOPMAssertionLevelKey as String] as? Int ?? 0) > 0 else { continue }
                held[type, default: 0] += 1
            }
        }
        return displayHeld(held)
    }

    static func displayHeld(_ assertions: [String: Int]) -> Bool {
        [kIOPMAssertionTypePreventUserIdleDisplaySleep as String, kIOPMAssertionTypeNoDisplaySleep as String]
            .contains { (assertions[$0] ?? 0) > 0 }
    }

    /// The app in front fills the screen.
    @MainActor static func fullScreen() -> Bool { NSApp?.currentSystemPresentationOptions.contains(.fullScreen) ?? false }

    /// The cheap answers first: the Focus files are read last.
    @MainActor static func now(inCall: Bool) -> Bool { inCall || fullScreen() || displayHeld() || focusOn() }
}
