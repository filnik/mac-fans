import AppKit
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

enum LidWatchdog {
    static func fresh(_ status: FancurveStatus?, now: Date) -> Bool {
        guard let status, status.state == .running else { return false }
        return abs(now.timeIntervalSince1970 - status.updated) <= 20
    }

    static func releaseKeepAwake(engaged: Bool, fresh: Bool, failed: Bool, level: Int) -> Bool {
        engaged && (!fresh || failed || level >= 2)
    }
}

/// Suppresses App Nap while the lease or the closed-lid guard needs the app. It allows idle system sleep.
final class LidActivity {
    private let token: NSObjectProtocol

    init(reason: String = "Renew the closed-lid lease") {
        token = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: reason)
    }

    deinit { ProcessInfo.processInfo.endActivity(token) }

    @MainActor static func externalDisplay() -> Bool {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            let display = CGDirectDisplayID(number.uint32Value)
            return CGDisplayIsOnline(display) != 0 && CGDisplayIsBuiltin(display) == 0
        }
    }
}

/// The power root domain's lid reading, refreshed by its general-interest notification and at wake.
@MainActor
final class LidStateObserver {
    // IOPM.h's kIOPMMessageClamshellStateChange uses a macro that Swift cannot import.
    nonisolated static let stateChangeMessage: UInt32 = (0x38 << 26) | (13 << 14) | 0x100

    private let root: io_service_t
    private var port: IONotificationPortRef?
    private var source: CFRunLoopSource?
    private var notifier: io_object_t = 0
    private let changed: (Bool?) -> Void

    /// A portable can temporarily lack the registry property. An internal battery identifies it in that case.
    static func canObserve(hasProperty: Bool, hasBattery: Bool) -> Bool { hasProperty || hasBattery }

    init?(hasBattery: Bool, changed: @escaping (Bool?) -> Void) {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        guard Self.canObserve(hasProperty: Self.property(root) != nil, hasBattery: hasBattery) else {
            IOObjectRelease(root)
            return nil
        }
        self.root = root
        self.changed = changed

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        guard let runLoopSource = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue(),
              IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { context, _, message, _ in
                  guard message == LidStateObserver.stateChangeMessage, let context else { return }
                  MainActor.assumeIsolated {
                      let observer = Unmanaged<LidStateObserver>.fromOpaque(context).takeUnretainedValue()
                      observer.changed(observer.closed)
                  }
              }, Unmanaged.passUnretained(self).toOpaque(), &notifier) == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            return
        }
        self.port = port
        self.source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
    }

    var closed: Bool? {
        guard let value = Self.property(root), CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }

    private static func property(_ root: io_service_t) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    isolated deinit {
        // The callback and removal are serialized on the same run loop. No queued task holds the refcon.
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if notifier != 0 { IOObjectRelease(notifier) }
        if let port { IONotificationPortDestroy(port) }
        IOObjectRelease(root)
    }
}

struct LidGuardPolling {
    var lidClosed: Bool?
    /// Nil when the service is absent or the guard is off.
    var step: StatusV2.LidGuard.Step?

    var active: Bool {
        guard let step else { return false }
        return lidClosed ?? (step != .idle)
    }

    func cadence(panelOpen: Bool) -> (interval: Duration, tolerance: Duration) {
        if panelOpen { return (.seconds(1), .milliseconds(100)) }
        if active { return (.milliseconds(2500), .milliseconds(100)) }
        return (.seconds(5), .seconds(1))
    }
}

/// Only the console session reports. When it cannot report, let the daemon fall back to its registry reading.
struct LidGuardDisplay {
    private var renewAt: SuspendingClock.Instant?

    mutating func update(enabled: Bool, now: SuspendingClock.Instant, online: () -> Bool?) -> Bool? {
        guard enabled else {
            renewAt = nil
            return nil
        }
        guard let online = online() else { return nil }
        guard online else {
            guard renewAt != nil else { return nil }
            renewAt = nil
            return false
        }
        if let renewAt, now < renewAt { return nil }
        renewAt = now + .seconds(30)
        return true
    }
}
