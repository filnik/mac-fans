import AppKit
import CoreGraphics

enum LidWatchdog {
    static func fresh(_ status: FancurveStatus?, now: Date) -> Bool {
        guard let status, status.state == .running else { return false }
        return abs(now.timeIntervalSince1970 - status.updated) <= 20
    }

    static func releaseKeepAwake(engaged: Bool, fresh: Bool, failed: Bool, level: Int) -> Bool {
        engaged && (!fresh || failed || level >= 2)
    }
}

/// Suppresses App Nap during the lease. This activity takes no sleep assertion of its own.
final class LidActivity {
    private let token = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Renew the closed-lid lease")

    deinit { ProcessInfo.processInfo.endActivity(token) }

    @MainActor static func externalDisplay() -> Bool {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            let display = CGDirectDisplayID(number.uint32Value)
            return CGDisplayIsOnline(display) != 0 && CGDisplayIsBuiltin(display) == 0
        }
    }
}
