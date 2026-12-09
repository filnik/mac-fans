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
    /// Registered, waiting for an administrator to allow it in System Settings › General › Login Items & Extensions.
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

/// The first launch of the released app from /Applications registers the service without a click. macOS still shows
/// its "Background item added" notice and waits for an administrator in Login Items & Extensions.
enum FirstLaunchInstall {
    /// Why the app leaves the service alone. Each condition blocks the install on its own.
    enum Blocker: String, Sendable, Equatable {
        case removedByUser, sourceInstall, notDeveloperID, notInApplications, notInBundle, alreadyRegistered
    }

    /// Set by Remove: from then on the app installs the service only when the user asks.
    static let removedKey = "serviceRemovedByUser"

    static func blocker(
        inApplications: Bool, developerID: Bool, sourceInstall: Bool, state: ServiceState, removedByUser: Bool
    ) -> Blocker? {
        if removedByUser { return .removedByUser }
        if sourceInstall || state == .legacy { return .sourceInstall }
        if !developerID { return .notDeveloperID }
        if !inApplications { return .notInApplications }
        switch state {
        case .notInstalled: return nil
        case .unavailable: return .notInBundle
        case .legacy: return .sourceInstall
        case .needsApproval, .enabled: return .alreadyRegistered
        }
    }
}

/// Durable work left by the daemon after a call or an interrupted command.
struct ServiceSettings: Sendable, Equatable {
    var pending = Set<String>()

    static func parse(_ text: String) -> Self {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        var result = Self()
        for source in ["ac", "battery"] {
            let legacy = Profile.isRetiredEnergyProfile(fields["profile_\(source)"] ?? "")
            let saved = fields["saved_powermode_\(source)"].map { ["0", "1", "2"].contains($0) } ?? false
            if (saved && !legacy) || fields["pending_powermode_\(source)"] == "1" {
                result.pending.insert(source)
            }
        }
        return result
    }

    /// nil when the file is there and could not be read: what waits in it is not known. A file that is not there is
    /// fancurve's defaults, with nothing saved.
    static func load(from path: String = FanService.settingsPath) -> ServiceSettings? {
        if let data = DaemonFile.read(path, limit: 4096) { return parse(String(decoding: data, as: UTF8.self)) }
        return access(path, F_OK) != 0 && errno == ENOENT ? ServiceSettings() : nil
    }

    /// SIGTERM gives the fans back first. The daemon then has five seconds to finish its energy work.
    static func waitForEnergy(settings: @Sendable () -> Self? = { load() }, limit: Duration = .seconds(5.5),
                              poll: Duration = .milliseconds(100)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while settings()?.pending.isEmpty != true {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: poll)
        }
        return true
    }
}

/// With the service gone nobody drives the fans: one left in manual, or `Ftst` left at 1 (M3 and M4 laptops, where
/// macOS then takes no fan back), stays as it is until the Mac restarts.
enum FanHandback {
    struct Reading: Sendable, Equatable {
        /// Each fan's mode: 0 automatic, 1 manual, -1 not readable.
        var modes: [Int32]
        /// 1 while macOS has let the fans go; -1 on a Mac without the key; -2 when it could not be read.
        var ftst: Int32
        /// false when the SMC could not be opened or the fans not counted: then nothing is known.
        var readable = true

        /// Proven, never assumed: every fan reads automatic, and `Ftst` reads 0 or this Mac has none. A fan or an
        /// `Ftst` that could not be read is not handed back. A Mac without fans has none to hold.
        var handedBack: Bool { readable && modes.allSatisfy { $0 == 0 } && (ftst == 0 || ftst == -1) }
        /// Read, and still with fancurve: a fan in manual, or `Ftst` at 1.
        var held: Bool { readable && (modes.contains(1) || ftst == 1) }
    }

    /// From the SMC's answers: `count` as `csmc_fan_count` gives it (below 0: not readable), `ftst` as `csmc_ftst`.
    static func reading(count: Int32, ftst: Int32, mode: (Int32) -> Int32) -> Reading {
        guard count >= 0 else { return Reading(modes: [], ftst: ftst, readable: false) }
        return Reading(modes: (0..<count).map(mode), ftst: ftst)
    }

    static func problem(_ last: Reading) -> String {
        last.held
            ? String(localized: "Removed, but the fans are still held at a fixed speed: fancurve was stopped before it could hand them back to macOS. They may stay like that until the Mac restarts, so restart it now.")
            : String(localized: "Removed, but Fan Monitor couldn’t read the fans to check they are back with macOS. If they stay at a fixed speed, restart the Mac.")
    }

    /// The last reading: handed back, or what was still wrong when `limit` ran out. `limit` covers the 90 s launchd
    /// gives fancurve to stop (`ExitTimeOut`): killed after that, it hands nothing back. A stop takes a few seconds as
    /// a rule; the whole time only with fans that do not answer.
    static func wait(
        read: @Sendable () async -> Reading, limit: Duration = .seconds(95), poll: Duration = .milliseconds(500)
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

/// Update and Repair: the registered service is taken out and the one inside this app registered again, so launchd
/// starts the binary that is in the bundle now. The steps are those of Stats' helper update (Kit/helpers.swift,
/// `reinstall` and `install`; MIT, Copyright © 2019 Serhiy Mytrovtsiy).
enum ServiceReinstall {
    struct System: Sendable {
        var state: @Sendable () async -> ServiceState
        /// nil, or what macOS answered.
        var unregister: @Sendable () async -> String?
        var register: @Sendable () async -> String?
        /// Waits for macOS to have the fans back (`FanHandback.wait`).
        var handback: @Sendable () async -> FanHandback.Reading
        var pause: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    /// Between the tries of a register that failed, about 10 s in all. Right after unregister, launchd may still be
    /// taking the old job down: on 6/12 two tries 40 ms apart both failed with SMAppService error 1, and Install three
    /// seconds later went through.
    static let retryPauses: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(3), .seconds(4)]

    enum Outcome: Sendable, Equatable {
        /// Registered again: enabled, or waiting for the approval.
        case registered
        /// Not a service the app registered and macOS allowed: nothing was done.
        case skipped
        /// The replacement could not take over. `held` records an unconfirmed handback to macOS. `notRemoved`: the
        /// old service refused to go and still has the fans, and the text is macOS's answer to unregister.
        case failed(String?, held: FanHandback.Reading?, notRemoved: Bool = false)
    }

    /// `running`: fancurve's status is fresh, so there is a fancurve to stop and fans to wait for.
    static func run(_ system: System, running: Bool, canBegin: @MainActor @Sendable () -> Bool = { true }) async -> Outcome {
        guard await system.state() == .enabled, await canBegin() else { return .skipped }
        // A service launchd has lost may refuse to go: registering it again is what counts.
        let refusal = await system.unregister()
        // launchd stops fancurve, which hands the fans back; the new one takes them whatever this reads.
        let last = running ? await system.handback() : nil
        var failure = await system.register()
        // Waiting for the approval, register throws and the status says so: only the status counts. Not registered,
        // it is tried again after a pause; the first time after unregister too, for a service launchd has lost.
        for (index, pause) in retryPauses.enumerated() {
            guard failure != nil, await system.state() == .notInstalled else { break }
            await system.pause(pause)
            if index == 0 { _ = await system.unregister() }
            failure = await system.register()
        }
        switch await system.state() {
        // A fancurve that refused to go and still has the fans was not replaced, whatever the registration reads.
        case .enabled where refusal != nil && last?.handedBack == false: return .failed(refusal, held: nil, notRemoved: true)
        case .enabled: return .registered
        case .needsApproval where last?.handedBack != false: return .registered
        default: return .failed(failure, held: last.flatMap { $0.handedBack ? nil : $0 })
        }
    }
}

/// The Fan service section of Settings, and the footer's way to it.
struct ServiceModel: Sendable, Equatable {
    enum Action: Sendable, Equatable { case install, remove, openLoginItems, update, repair }
    /// `handingBack`: removed, waiting for macOS to take the fans back (`FanHandback.wait`).
    enum Activity: Sendable, Equatable { case installing, removing, handingBack, updating, repairing }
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
    /// The note says what went wrong: it offers the problem report.
    var report = false

    static let hidden = ServiceModel()

    /// `running`: fancurve's status file is fresh. `outdated`: the fancurve that is running is older than this app.
    /// `problem`: what went wrong with the last Install, Remove, Update or Repair.
    static func make(
        state: ServiceState, running: Bool, outdated: Bool = false, activity: Activity? = nil, problem: String? = nil
    ) -> ServiceModel {
        var model = ServiceModel(visible: true)
        let outdated = running && outdated
        // A service the app did not register is updated where it came from: there is no button for it.
        let fromSource = String(localized: "The fan service that is running is older than this app. It comes from a source build: run sudo ./install.sh again to update it.")
        switch state {
        case .unavailable:
            guard outdated else { return .hidden }
            model.title = String(localized: "Update needed", comment: "The fan service is older than the app")
            model.note = fromSource
        case .legacy:
            model.title = String(localized: "Installed with install.sh")
            model.healthy = running && !outdated
            model.note = outdated ? fromSource
                : String(localized: "This service comes from a source build, so Fan Monitor leaves it alone. To let the app install it instead, run sudo ./uninstall.sh first.")
        case .notInstalled:
            model.title = String(localized: "Not installed")
            model.note = String(localized: "fancurve is the background service that runs the fan curve and the profiles, as root. After Install, macOS asks an administrator to allow it in System Settings › General › Login Items & Extensions.")
            model.buttons = [Button(title: String(localized: "Install…"), action: .install, primary: true)]
            model.needsSetup = true
        case .needsApproval:
            model.title = String(localized: "Waiting for approval")
            model.note = String(localized: "Allow Fan Monitor in System Settings › General › Login Items & Extensions. It takes an administrator.")
            model.buttons = [
                Button(title: String(localized: "Login Items…"), action: .openLoginItems, primary: true),
                Button(title: String(localized: "Remove"), action: .remove),
            ]
            model.needsSetup = true
        case .enabled:
            let remove = Button(title: String(localized: "Remove"), action: .remove)
            if outdated {
                // One update: the app's. The new app puts its fancurve in by itself (FanMonitorApp.updateOlderService);
                // a button appears only when that failed, and it is Repair, the same step again (6/12).
                model.title = String(localized: "Update pending", comment: "The fan service: the updated app will update it by itself")
                model.note = String(localized: "Fan Monitor updates the fan service by itself once no call is on, the fans aren’t set by hand and the chip has cooled down, or after 15 minutes of heat. macOS has the fans for a few seconds in between.")
                model.buttons = problem == nil ? [remove] : [Button(title: String(localized: "Repair", comment: "Button: register the fan service again"), action: .repair, primary: true), remove]
                model.needsSetup = problem != nil
            } else if running {
                model.title = String(localized: "Running", comment: "The fan service")
                model.healthy = true
                model.note = String(localized: "Starts with the Mac. Remove gives the fans back to macOS.")
                model.buttons = [remove]
            } else {
                model.title = String(localized: "Installed, not running")
                model.note = String(localized: "It should start within seconds. If it doesn’t, press Repair: macOS can lose the service when Fan Monitor is moved or updated.")
                model.buttons = [Button(title: String(localized: "Repair", comment: "Button: register the fan service again"), action: .repair, primary: true), remove]
            }
        }
        if let activity {
            switch activity {
            case .installing:
                model.title = String(localized: "Installing…")
            case .removing:
                model.title = String(localized: "Removing…")
                model.note = String(localized: "Stopping fancurve and returning the fans to macOS.")
            case .handingBack:
                model.title = String(localized: "Removing…")
                model.note = String(localized: "Waiting for macOS to take the fans back from fancurve. This can take up to 95 seconds.")
            case .updating, .repairing:
                model.title = activity == .updating ? String(localized: "Updating…") : String(localized: "Repairing…")
                model.note = String(localized: "Registering the fan service inside this app again. A fancurve that is running first hands the fans back to macOS: that can take up to 95 seconds.")
            }
            model.busy = true
            model.needsSetup = false
        }
        if let problem {
            model.note = problem
            model.report = true
        }
        return model
    }
}

/// Installs and removes fancurve with SMAppService: the service lives inside the app bundle, and an administrator
/// allows it in System Settings › General › Login Items & Extensions.
@MainActor
@Observable
final class ServiceController {
    private(set) var state = ServiceState.unavailable
    private(set) var activity: ServiceModel.Activity?
    private(set) var problem: String?
    @ObservationIgnored private let embedded = FanService.isEmbedded()
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// Ends a call's quiet in the app as well, so a renewal can't take it again while the service is removed.
    @ObservationIgnored var endQuiet: (@MainActor () -> Void)?
    /// Remove went through: the app stops opening at login too.
    @ObservationIgnored var removed: (@MainActor () -> Void)?

    func model(running: Bool, outdated: Bool) -> ServiceModel {
        ServiceModel.make(state: state, running: running, outdated: outdated, activity: activity, problem: problem)
    }

    /// While the panel is open: the approval happens in System Settings, and nothing announces it.
    func panelOpened() {
        guard embedded else { return }
        watchApproval { [weak self] in await self?.refresh() }
    }

    deinit { watching?.cancel() }

    func watchApproval(_ refresh: @escaping @MainActor () async -> Void) {
        guard watching == nil else { return }
        watching = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func panelClosed() {
        watching?.cancel()
        watching = nil
        problem = nil
    }

    /// At launch: installs the service when FirstLaunchInstall finds nothing against it. `developerID` comes from the
    /// caller, which knows the signature (SparkleController.isDistribution). The task ends true when it registered.
    @discardableResult
    func installAtFirstLaunch(developerID: Bool, defaults: UserDefaults = .standard) -> Task<Bool, Never>? {
        guard embedded else { return nil }
        return Task {
            let state = await Self.read()
            let blocker = FirstLaunchInstall.blocker(
                inApplications: FanService.canInstall(), developerID: developerID, sourceInstall: FanService.isLegacy(),
                state: state, removedByUser: defaults.bool(forKey: FirstLaunchInstall.removedKey))
            if activity == nil { self.state = state }
            if let blocker {
                AppLog.service.notice("first launch install skipped: \(blocker.rawValue, privacy: .public)")
                return false
            }
            guard activity == nil else { return false }
            AppLog.service.notice("first launch install: begins")
            activity = .installing
            await install()
            await finish()
            return true
        }
    }

    @ObservationIgnored private var attemptedAutomaticUpdate = false
    @ObservationIgnored private var automaticSkip = LogChanges<String>()

    /// Whether the automatic update may begin: `go`, `quiet` while an update is already at work (this one, or one the
    /// user started: nothing to say until it ends), or skipped with the reason for the log.
    enum AutomaticGate: Sendable, Equatable { case go, quiet, skip(String) }

    nonisolated static func automaticGate(
        embedded: Bool, activity: ServiceModel.Activity?, attempted: Bool, state: ServiceState, canInstall: Bool, legacy: Bool
    ) -> AutomaticGate {
        if activity == .updating { return .quiet }
        let skip = !embedded ? "the service is not in the bundle"
            : activity.map { "another step on the service is at work (\($0))" }
            ?? (attempted ? "it ran once since the app started and did not bring the new service; Repair tries again"
            : !(state == .unavailable || state == .enabled) ? "service \(state)"
            : !canInstall ? "the app is not in Applications" : legacy ? "a legacy service is installed" : nil)
        return skip.map(AutomaticGate.skip) ?? .go
    }

    func updateAutomatically(when safe: @escaping @MainActor @Sendable () -> Bool) {
        switch Self.automaticGate(
            embedded: embedded, activity: activity, attempted: attemptedAutomaticUpdate, state: state,
            canInstall: FanService.canInstall(), legacy: FanService.isLegacy()) {
        case .quiet: return
        case .skip(let skip):
            if automaticSkip.changed(skip) { AppLog.service.notice("automatic service update skipped: \(skip, privacy: .public)") }
            return
        case .go: break
        }
        automaticSkip = LogChanges()
        activity = .updating
        AppLog.service.notice("automatic service update: begins")
        Task {
            await reinstall(step: "automatic service update") {
                // Check the fresh fan and microphone state again after the asynchronous registration lookup.
                guard safe() else {
                    AppLog.service.notice("automatic service update: no longer safe after the status lookup, waits")
                    return false
                }
                self.attemptedAutomaticUpdate = true
                return true
            }
            await finish()
        }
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
            UserDefaults.standard.set(true, forKey: FirstLaunchInstall.removedKey)
            activity = .removing
            Task {
                await remove()
                await finish()
            }
        case .update, .repair:
            attemptedAutomaticUpdate = true
            activity = action == .update ? .updating : .repairing
            Task {
                await reinstall(step: action == .update ? "update" : "repair")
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
        let before = await Self.read()
        guard before == .notInstalled else {
            AppLog.service.notice("install: nothing to do, service \("\(before)", privacy: .public)")
            return
        }
        guard FanService.canInstall() else {
            AppLog.service.error("install: the app is not in Applications")
            problem = Self.moveFirst
            return
        }
        // Waiting for the approval, register throws and the status says requiresApproval: only the status counts.
        let failure = await Self.register()
        let after = await Self.read()
        AppLog.service.notice("install: service \("\(after)", privacy: .public)")
        if after == .notInstalled { problem = Self.notRegistered(failure) }
    }

    private static var moveFirst: String {
        String(localized: "Move Fan Monitor to the Applications folder and open it from there: macOS starts the service from where the app is.")
    }

    private static func notRegistered(_ failure: String?) -> String {
        failure.map { String(localized: "macOS did not register the fan service: \($0)") }
            ?? String(localized: "macOS did not register the fan service.")
    }

    private static func notRemoved(_ failure: String) -> String {
        String(localized: "macOS did not remove the fan service: \(failure)")
    }

    private nonisolated static func register() async -> String? {
        await Task.detached { () -> String? in
            let service = SMAppService.daemon(plistName: FanService.plistName)
            do {
                try service.register()
                ServiceLog.step("register", nil, status: service.status)
                return nil
            } catch {
                ServiceLog.step("register", error, status: service.status)
                return error.localizedDescription
            }
        }.value
    }

    private nonisolated static func unregister() async -> String? {
        await Task.detached { () -> String? in
            let service = SMAppService.daemon(plistName: FanService.plistName)
            do {
                try await service.unregister()
                ServiceLog.step("unregister", nil, status: service.status)
                return nil
            } catch {
                ServiceLog.step("unregister", error, status: service.status)
                return error.localizedDescription
            }
        }.value
    }

    /// Update and Repair. The energy mode needs nothing here: fancurve puts it back when it stops, and the new one
    /// sets the profile's again.
    private func reinstall(step: String, canBegin: @MainActor @Sendable () -> Bool = { true }) async {
        guard FanService.canInstall() else {
            AppLog.service.error("\(step, privacy: .public): the app is not in Applications")
            problem = Self.moveFirst
            return
        }
        let system = ServiceReinstall.System(
            state: { await Self.read() }, unregister: { await Self.unregister() }, register: { await Self.register() },
            handback: {
                let last = await FanHandback.wait(read: { await SMCReader.shared.handback() })
                ServiceLog.handback(last)
                return last
            })
        let outcome = await ServiceReinstall.run(system, running: FancurveStatus.load(now: .now) != nil, canBegin: canBegin)
        AppLog.service.notice("\(step, privacy: .public): \(ServiceLog.name(outcome), privacy: .public)")
        if case .failed(let failure, let held, let notRemoved) = outcome {
            problem = held.map(FanHandback.problem) ?? (notRemoved ? failure.map(Self.notRemoved) : nil) ?? Self.notRegistered(failure)
        }
    }

    private func remove() async {
        let before = await Self.read()
        guard before == .enabled || before == .needsApproval else {
            AppLog.service.notice("remove: nothing to do, service \("\(before)", privacy: .public)")
            return
        }
        let failure = await Self.unregister()
        if let failure, await Self.read() != .notInstalled {
            AppLog.service.error("remove: the service is still registered")
            problem = Self.notRemoved(failure)
            return
        }
        endQuiet?()
        removed?()
        activity = .handingBack
        let last = await FanHandback.wait(read: { await SMCReader.shared.handback() })
        ServiceLog.handback(last)
        if !last.handedBack {
            problem = FanHandback.problem(last)
        } else if !(await ServiceSettings.waitForEnergy()) {
            AppLog.service.error("remove: fancurve did not confirm the final power mode in time")
            problem = String(localized: "Removed. Check the energy mode in System Settings › Battery. fancurve could not confirm the final mode.")
        } else {
            AppLog.service.notice("remove: done, fans and power mode back to macOS")
        }
    }

    private func finish() async {
        let fresh = await Self.read()
        activity = nil
        state = fresh
    }
}

/// The service steps in the unified log (S01): SMAppService's status and error codes as names and numbers; macOS's
/// message stays private.
enum ServiceLog {
    static func name(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "notRegistered"
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound: "notFound"
        @unknown default: "status \(status.rawValue)"
        }
    }

    static func name(_ outcome: ServiceReinstall.Outcome) -> String {
        switch outcome {
        case .registered: "registered again"
        case .skipped: "skipped: not an enabled service, or no longer safe to begin"
        case .failed(_, let held, let notRemoved):
            "failed" + (notRemoved ? ", the old service refused to go and still has the fans" : "")
                + (held != nil ? ", the fans were not confirmed back with macOS" : "")
        }
    }

    static func step(_ step: String, _ error: (any Error)?, status: SMAppService.Status) {
        if let error, step == "register", status == .requiresApproval {
            // What a first register does: macOS registered the service and waits for the user in Login Items.
            AppLog.service.notice("register ok: waiting for approval in Login Items (\(LogCode(error).description, privacy: .public))")
        } else if let error {
            AppLog.service.error("\(step, privacy: .public) failed: \(LogCode(error).description, privacy: .public), status \(name(status), privacy: .public), \(error.localizedDescription)")
        } else {
            AppLog.service.notice("\(step, privacy: .public) ok: status \(name(status), privacy: .public)")
        }
    }

    static func handback(_ last: FanHandback.Reading) {
        AppLog.service.notice("fans back to macOS: \(handback(text: last), privacy: .public)")
    }

    /// "confirmed (modes 0 0, no Ftst on this Mac)": each fan's mode, 0 automatic and 1 manual, and the unlock key.
    static func handback(text last: FanHandback.Reading) -> String {
        guard last.readable else { return "NOT confirmed (the SMC could not be read)" }
        let ftst = switch last.ftst {
        case -1: "no Ftst on this Mac"
        case -2: "Ftst not readable"
        default: "Ftst \(last.ftst)"
        }
        let modes = last.modes.isEmpty ? "no fans" : "modes " + last.modes.map(String.init).joined(separator: " ")
        return (last.handedBack ? "confirmed" : "NOT confirmed") + " (\(modes), \(ftst))"
    }
}
