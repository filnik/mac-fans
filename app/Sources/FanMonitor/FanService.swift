import Foundation
import Observation
import ServiceManagement

/// Where fancurve, the fan service, comes from and whether macOS lets it run.
enum ServiceState: Sendable, Equatable {
    /// This build has no fancurve inside (scripts/run.sh): from source the service comes from install.sh.
    case unavailable
    /// install.sh's service is installed: the app leaves it alone.
    case legacy
    case notInstalled
    /// Registered, waiting for an administrator to allow it in System Settings › Login Items.
    case needsApproval
    /// Registered and allowed: launchd starts it with the Mac.
    case enabled

    /// install.sh's service wins: with it there the app registers and removes nothing.
    static func make(status: SMAppService.Status, embedded: Bool, legacy: Bool) -> ServiceState {
        guard embedded else { return .unavailable }
        if legacy { return .legacy }
        switch status {
        case .enabled: return .enabled
        case .requiresApproval: return .needsApproval
        // A service never registered reads as notFound, one removed as notRegistered.
        default: return .notInstalled
        }
    }
}

enum FanService {
    /// The same label as install.sh's service, so launchd never runs the two together.
    static let plistName = "dev.neednerd.fancurve.plist"
    static let legacyPlist = "/Library/LaunchDaemons/" + plistName
    static var settingsPath: String {
        ProcessInfo.processInfo.environment["FANCURVE_SETTINGS"] ?? "/Library/Application Support/fancurve/settings"
    }

    static func isLegacy(exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        exists(legacyPlist)
    }

    /// release.sh puts fancurve's launchd plist where SMAppService looks for it.
    static func isEmbedded(
        in bundle: URL = Bundle.main.bundleURL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        exists(bundle.appendingPathComponent("Contents/Library/LaunchDaemons/" + plistName).path)
    }

    /// launchd starts the service from where the app was when it registered it: not from the disk image, Downloads
    /// or the random folder macOS runs a quarantined app from.
    static func canInstall(from bundle: URL = Bundle.main.bundleURL) -> Bool {
        bundle.standardizedFileURL.path.hasPrefix("/Applications/")
    }
}

/// What removing the service needs from fancurve's settings file (PROTOCOL.md): the profiles, and the energy mode
/// fancurve found before a profile changed it.
struct ServiceSettings: Sendable, Equatable {
    var profiles: [StatusV2.PowerSource: Profile] = [:]
    /// Only the power sources with a mode to put back.
    var savedModes: [StatusV2.PowerSource: Int] = [:]

    static func parse(_ text: String) -> ServiceSettings {
        var settings = ServiceSettings()
        for line in text.split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            for source in [StatusV2.PowerSource.ac, .battery] {
                if pair[0] == "profile_\(source.rawValue)" { settings.profiles[source] = Profile(rawValue: pair[1]) }
                if pair[0] == "saved_powermode_\(source.rawValue)", let mode = Int(pair[1]), (0...2).contains(mode) {
                    settings.savedModes[source] = mode
                }
            }
        }
        return settings
    }

    static func load() -> ServiceSettings {
        parse(DaemonFile.read(FanService.settingsPath, limit: 4096).map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    /// fancurve puts a saved mode back when the source's profile sets none: Apple in place of Low Power and High
    /// Power, which leave the fans to macOS too. A profile that already sets none is sent again, to make it retry.
    var restoreCommands: [String] {
        [StatusV2.PowerSource.ac, .battery].filter { savedModes[$0] != nil }.map { source in
            let profile = profiles[source] ?? .moderate
            return DaemonClient.profile(source, profile.powermode == nil ? profile : .apple)
        }
    }
}

/// Before the service goes, fancurve puts back the energy mode a profile changed, as uninstall.sh does with pmset:
/// afterwards nobody would.
enum EnergyRestore {
    enum Outcome: Sendable, Equatable {
        case nothingToRestore, restored
        /// fancurve isn't running: the mode stays as the profile set it.
        case unreachable
        /// fancurve answered but the mode is still to put back: the service stays.
        case failed
    }

    /// `limit` covers fancurve's next cycle and its 5 s for pmset.
    static func run(
        client: DaemonClient, settings: @Sendable () -> ServiceSettings = ServiceSettings.load, limit: Duration = .seconds(10),
        poll: Duration = .milliseconds(300)
    ) async -> Outcome {
        let commands = settings().restoreCommands
        guard !commands.isEmpty else { return .nothingToRestore }
        for command in commands {
            do {
                try await client.command(command)
            } catch DaemonClient.Failure.unavailable {
                return .unreachable
            } catch {
                return .failed
            }
        }
        let deadline = ContinuousClock.now + limit
        while !settings().savedModes.isEmpty {
            guard ContinuousClock.now < deadline else { return .failed }
            try? await Task.sleep(for: poll)
        }
        return .restored
    }
}

/// With the service gone nobody drives the fans: one left in manual, or `Ftst` left at 1 (M3 and M4 laptops, where
/// macOS then takes no fan back), stays as it is until the Mac restarts.
enum FanHandback {
    struct Reading: Sendable, Equatable {
        /// Each fan's mode: 0 automatic, 1 manual, -1 not readable.
        var modes: [Int32]
        /// 1 while macOS has let the fans go; -1 on a Mac without the key.
        var ftst: Int32
        /// false when the SMC could not be opened: then nothing is known, and nothing counts as handed back.
        var readable = true

        var handedBack: Bool { readable && !modes.contains(1) && ftst != 1 }
    }

    static func problem(_ last: Reading) -> String {
        last.readable
            ? "Removed, but the fans are still held at a fixed speed: fancurve was stopped before it could "
                + "hand them back to macOS. They may stay like that until the Mac restarts, so restart it now."
            : "Removed, but Fan Monitor couldn’t read the fans to check they are back with macOS. "
                + "If they stay at a fixed speed, restart the Mac."
    }

    /// The last reading: handed back, or what was still wrong when `limit` ran out. `limit` covers the 30 s launchd
    /// gives fancurve to stop (`ExitTimeOut`): killed after that, it hands nothing back.
    static func wait(
        read: @Sendable () async -> Reading, limit: Duration = .seconds(35), poll: Duration = .milliseconds(500)
    ) async -> Reading {
        let deadline = ContinuousClock.now + limit
        var last = await read()
        while !last.handedBack, ContinuousClock.now < deadline {
            try? await Task.sleep(for: poll)
            last = await read()
        }
        return last
    }
}

/// The Fan service section of Settings, and the footer's way to it.
struct ServiceModel: Sendable, Equatable {
    enum Action: Sendable, Equatable { case install, remove, openLoginItems }
    enum Activity: Sendable, Equatable { case installing, removing }
    struct Button: Sendable, Equatable {
        var title: String
        var action: Action
        var primary = false
    }

    var visible = false
    var title = ""
    var healthy = false
    var note = ""
    var buttons: [Button] = []
    var busy = false
    /// The footer offers Settings while the service still needs the user.
    var needsSetup = false

    static let hidden = ServiceModel()

    /// `running`: fancurve's status file is fresh. `problem`: what went wrong with the last Install or Remove.
    static func make(state: ServiceState, running: Bool, activity: Activity? = nil, problem: String? = nil) -> ServiceModel {
        var model = ServiceModel(visible: true)
        switch state {
        case .unavailable:
            return .hidden
        case .legacy:
            model.title = "Installed with install.sh"
            model.healthy = running
            model.note = "This service comes from a source build, so Fan Monitor leaves it alone. "
                + "To let the app install it instead, run sudo ./uninstall.sh first."
        case .notInstalled:
            model.title = "Not installed"
            model.note = "fancurve is the background service that runs the fan curve and the profiles, as root. "
                + "After Install, macOS asks an administrator to allow it in System Settings › Login Items."
            model.buttons = [Button(title: "Install…", action: .install, primary: true)]
            model.needsSetup = true
        case .needsApproval:
            model.title = "Waiting for approval"
            model.note = "Allow Fan Monitor in System Settings › General › Login Items. It takes an administrator."
            model.buttons = [
                Button(title: "Login Items…", action: .openLoginItems, primary: true), Button(title: "Remove", action: .remove),
            ]
            model.needsSetup = true
        case .enabled:
            model.title = running ? "Running" : "Installed, not running"
            model.healthy = running
            model.note = running
                ? "fancurve starts with the Mac. Remove stops it, hands the fans back to macOS and puts back the energy mode a profile changed."
                : "It should start within seconds. If you moved or updated Fan Monitor, remove the service and install it again."
            model.buttons = [Button(title: "Remove", action: .remove)]
        }
        if let activity {
            model.title = activity == .installing ? "Installing…" : "Removing…"
            model.busy = true
            model.needsSetup = false
        }
        if let problem { model.note = problem }
        return model
    }
}

/// Installs and removes fancurve with SMAppService: the service lives inside the app bundle, and an administrator
/// allows it in System Settings › Login Items.
@MainActor
@Observable
final class ServiceController {
    private(set) var state = ServiceState.unavailable
    private(set) var activity: ServiceModel.Activity?
    private(set) var problem: String?
    @ObservationIgnored private let embedded = FanService.isEmbedded()
    @ObservationIgnored private let client = DaemonClient()
    @ObservationIgnored private var watching: Task<Void, Never>?

    func model(running: Bool) -> ServiceModel {
        ServiceModel.make(state: state, running: running, activity: activity, problem: problem)
    }

    /// While the panel is open: the approval happens in System Settings, and nothing announces it.
    func panelOpened() {
        guard embedded, watching == nil else { return }
        watching = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func panelClosed() {
        watching?.cancel()
        watching = nil
        problem = nil
    }

    func perform(_ action: ServiceModel.Action) {
        guard activity == nil else { return }
        problem = nil
        switch action {
        case .openLoginItems:
            SMAppService.openSystemSettingsLoginItems()
        case .install:
            activity = .installing
            Task {
                await install()
                await finish()
            }
        case .remove:
            activity = .removing
            Task {
                await remove()
                await finish()
            }
        }
    }

    private func refresh() async {
        guard embedded, activity == nil else { return }
        let fresh = await Self.read()
        if activity == nil { state = fresh }
    }

    /// Off the main thread: the status is a round trip to the system.
    private nonisolated static func read() async -> ServiceState {
        await Task.detached {
            ServiceState.make(
                status: SMAppService.daemon(plistName: FanService.plistName).status, embedded: true, legacy: FanService.isLegacy())
        }.value
    }

    private func install() async {
        guard await Self.read() == .notInstalled else { return }
        guard FanService.canInstall() else {
            problem = "Move Fan Monitor to the Applications folder and open it from there: macOS starts the service from where the app is."
            return
        }
        // Waiting for the approval, register throws and the status says requiresApproval: only the status counts.
        let failure = await Task.detached { () -> String? in
            do {
                try SMAppService.daemon(plistName: FanService.plistName).register()
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if await Self.read() == .notInstalled {
            problem = "macOS did not register the fan service" + (failure.map { ": \($0)" } ?? ".")
        }
    }

    private func remove() async {
        let before = await Self.read()
        guard before == .enabled || before == .needsApproval else { return }
        let restore = await EnergyRestore.run(client: client)
        guard restore != .failed else {
            problem = "fancurve could not put the energy mode back, so the service is still installed. Try again."
            return
        }
        let failure = await Task.detached { () -> String? in
            do {
                try await SMAppService.daemon(plistName: FanService.plistName).unregister()
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let failure, await Self.read() != .notInstalled {
            problem = "macOS did not remove the fan service: \(failure)"
        } else if case let last = await FanHandback.wait(read: { await SMCReader.shared.handback() }), !last.handedBack {
            problem = FanHandback.problem(last)
        } else if restore == .unreachable {
            problem = "Removed. fancurve wasn’t running, so the energy mode a profile set is still on: change it in System Settings › Battery."
        }
    }

    private func finish() async {
        let fresh = await Self.read()
        activity = nil
        state = fresh
    }
}
