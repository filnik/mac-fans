import AppKit
import Observation
import ServiceManagement

/// Fan Monitor itself in System Settings › General › Login Items, as **Open at login** shows it.
enum LoginItemStatus: Sendable, Equatable {
    case on, off
    /// Registered, waiting for the user to turn it on in Login Items: the switch reads off.
    case needsApproval
    /// Not an app macOS can open at login, such as a `swift build` binary; also the state until the first read.
    case unavailable
    /// An app outside /Applications: the disk image, Downloads or a translocated copy.
    case notInApplications

    /// Some macOS 13 and 14 builds say `.notFound` for an app that was never registered: it reads off.
    static func make(_ status: SMAppService.Status) -> LoginItemStatus {
        switch status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        case .notFound, .notRegistered: .off
        @unknown default: .off
        }
    }

    var registered: Bool { self == .on || self == .needsApproval }
    var changeable: Bool { self == .on || self == .off || self == .needsApproval }
}

/// What macOS keeps of the login item: `SMAppService.mainApp` in the app, a fake in the tests.
protocol LoginItemSystem: Sendable {
    func status() -> LoginItemStatus
    func register() throws
    func unregister() throws
}

struct MainAppLoginItem: LoginItemSystem {
    /// Only an app bundle can be a login item; a bare binary never asks macOS.
    let isApp: Bool

    init(isApp: Bool = Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app") {
        self.isApp = isApp
    }

    func status() -> LoginItemStatus { isApp ? LoginItemStatus.make(SMAppService.mainApp.status) : .unavailable }
    func register() throws { if isApp { try SMAppService.mainApp.register() } }
    func unregister() throws { if isApp { try SMAppService.mainApp.unregister() } }
}

/// Open at login is on by default: the first launch of a version with the switch registers the app once. From then on
/// only the user turns it on or off, in the app or in System Settings.
enum LoginItemDefault {
    static let appliedKey = "openAtLoginDefaultApplied"
    /// Before the default, after the service's first install or its automatic update, so macOS's notices and
    /// registrations don't overlap.
    static let pause: Duration = .seconds(8)
    /// The longest wait for a step on the service at work, in seconds.
    static let busyLimit = 120

    /// The pause, then while `busy` (a step on the service at work), at most `busyLimit` seconds more.
    @MainActor
    static func settle(busy: () -> Bool, sleep: (Duration) async -> Void) async {
        await sleep(pause)
        var waited = 0
        while busy(), waited < busyLimit {
            await sleep(.seconds(1))
            waited += 1
        }
    }

    /// macOS opened the app as a login item, maybe one added by hand that `SMAppService.mainApp` doesn't see.
    static func launchedAsLoginItem(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    enum Step: Sendable, Equatable {
        case register
        /// Already registered, by the user or an earlier copy: only remembered.
        case remember
        /// Not now and not remembered: a later launch decides. The reason is for the log.
        case wait(String)
        /// Applied once already.
        case done
    }

    /// `allowed`: the Developer ID app in /Applications, the copy that starts with the Mac. `removed`: the user pressed
    /// Remove. `atLogin`: this launch came from a login item.
    static func step(applied: Bool, removed: Bool, allowed: Bool, atLogin: Bool, status: LoginItemStatus) -> Step {
        if applied || removed { return .done }
        if !allowed { return .wait("not the Developer ID app in Applications") }
        if atLogin { return .remember }
        switch status {
        case .unavailable: return .wait("not an app macOS can open at login")
        case .notInApplications: return .wait("not the Developer ID app in Applications")
        case .on, .needsApproval: return .remember
        case .off: return .register
        }
    }
}

/// The **Open at login** switch in Settings › General.
@MainActor
@Observable
final class LoginItemController {
    private(set) var status = LoginItemStatus.unavailable
    @ObservationIgnored private let system: any LoginItemSystem
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let inApplications: Bool
    /// Reads and changes run one at a time, in call order: a read never lands after a later change.
    @ObservationIgnored private var queue: Task<Void, Never>?

    init(system: any LoginItemSystem = MainAppLoginItem(), defaults: UserDefaults = .standard, inApplications: Bool = FanService.canInstall()) {
        self.system = system
        self.defaults = defaults
        self.inApplications = inApplications
    }

    /// The user can change it in System Settings at any time: read again whenever Settings or the app comes back.
    func refresh() async {
        await serially { self.status = await self.read() }
    }

    /// An explicit choice settles the default.
    func set(_ on: Bool) async {
        await serially {
            guard self.status.changeable else { return }
            self.defaults.set(true, forKey: LoginItemDefault.appliedKey)
            await self.change(register: on, step: on ? "register" : "unregister")
        }
    }

    /// The switch: on while it reads off; off while on or waiting for approval, which unregisters.
    func toggle() async {
        await set(!status.registered)
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// At launch, after the pause. A register that failed is tried again at the next launch.
    func applyDefaultOnce(allowed: Bool, atLogin: Bool = false) async {
        await serially {
            let before = await self.read()
            self.status = before
            let step = LoginItemDefault.step(
                applied: self.defaults.bool(forKey: LoginItemDefault.appliedKey),
                removed: self.defaults.bool(forKey: FirstLaunchInstall.removedKey), allowed: allowed, atLogin: atLogin, status: before)
            switch step {
            case .done: return
            case .wait(let reason):
                AppLog.launch.notice("open at login: default not applied yet, \(reason, privacy: .public)")
                return
            case .remember:
                let why = atLogin ? "opened as a login item" : Self.name(before)
                AppLog.launch.notice("open at login: default already in place, \(why, privacy: .public)")
            case .register:
                AppLog.launch.notice("open at login: on by default, registering")
                guard await self.change(register: true, step: "register").registered else { return }
            }
            self.defaults.set(true, forKey: LoginItemDefault.appliedKey)
        }
    }

    /// Remove takes the app's traces away: it stops opening at login too, and the default never brings it back.
    func serviceRemoved() async {
        defaults.set(true, forKey: LoginItemDefault.appliedKey)
        await serially {
            guard await self.read().registered else { return }
            await self.change(register: false, step: "unregister after Remove")
        }
    }

    private func serially(_ body: @escaping @MainActor () async -> Void) async {
        let previous = queue
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        queue = task
        await task.value
    }

    @discardableResult
    private func change(register: Bool, step: String) async -> LoginItemStatus {
        let system = system
        let (error, fresh) = await Task.detached { () -> ((any Error)?, LoginItemStatus) in
            do {
                try register ? system.register() : system.unregister()
                return (nil, system.status())
            } catch {
                return (error, system.status())
            }
        }.value
        if let error {
            AppLog.launch.error("open at login: \(step, privacy: .public) failed: \(LogCode(error).description, privacy: .public), \(Self.name(fresh), privacy: .public)")
        } else {
            AppLog.launch.notice("open at login: \(step, privacy: .public) ok, \(Self.name(fresh), privacy: .public)")
        }
        status = fresh
        return fresh
    }

    private func read() async -> LoginItemStatus {
        guard inApplications else { return .notInApplications }
        let system = system
        return await Task.detached { system.status() }.value
    }

    nonisolated static func name(_ status: LoginItemStatus) -> String {
        switch status {
        case .on: "on"
        case .off: "off"
        case .needsApproval: "waiting for approval in Login Items"
        case .unavailable: "not available in this build"
        case .notInApplications: "not in Applications"
        }
    }
}
