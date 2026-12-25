import AppKit
import SwiftUI
import UserNotifications

/// AppKit runs the app, not a SwiftUI `App`: that needs a scene, and macOS opened the empty one at launch (0.1.9).
@main
@MainActor
enum FanMonitorApp {
    /// NSApplication holds its delegate weakly.
    private static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        delegate = AppDelegate()
        app.delegate = delegate
        app.mainMenu = MainMenu.make()
        app.run()
    }
}

private struct PanelHost: View {
    let store: MonitorStore
    let donation: DonationAsker
    let updates: SparkleController
    let closePanel: () -> Void
    let service: ServiceController
    let report: ReportController
    let crashes: CrashOffers
    let guardian: GuardController
    let language: LanguageController
    let loginItem: LoginItemController
    var body: some View {
        var actions = store.actions
        actions.donate = { donation.answer($0) }
        actions.service = { service.perform($0) }
        actions.setAutomaticUpdates = updates.setAutomatic
        actions.setUpdateNotice = updates.setNotify
        actions.checkForUpdates = { closePanel(); updates.check() }
        actions.report = { report.show() }
        actions.answerCrash = { choice in
            if choice == .review, let crash = crashes.showing { report.show(crash: crash.summary) }
            crashes.dismiss(never: choice == .never)
        }
        actions.reportAction = { report.perform($0, description: $1) }
        actions.setCommandScope = { guardian.setScope($0) }
        actions.setRunaway = { guardian.set($0, $1) }
        actions.setLanguage = { language.select($0) }
        actions.toggleOpenAtLogin = { Task { await loginItem.toggle() } }
        actions.openLoginItems = { loginItem.openLoginItems() }
        actions.refreshLoginItem = { Task { await loginItem.refresh() } }
        return PanelView(
            model: store.model, history: store.history, data: store.data, sheet: store.sheet, donation: donation.showing,
            notice: store.notice, service: service.model(running: store.model.link != .notRunning, outdated: store.model.link.isOld), report: report.sheet,
            crashOffer: crashes.showing != nil,
            runaway: guardian.settings, language: language.setting, updates: updates.settings, loginItem: loginItem.status, batteryRequests: store.batteryRequests,
            lidRequests: store.lidRequests, actions: actions)
    }
}

/// A borderless window can only take the keyboard (⌘Q, Esc) if it says so.
private final class PanelWindow: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let store = MonitorStore()
    private let donation = DonationAsker()
    private let updates = SparkleController()
    private let service = ServiceController()
    private let diagnosticSources = DiagnosticSources.live(smc: SMCReader.reportSummary)
    private lazy var report = ReportController(sources: diagnosticSources)
    private let crashes = CrashOffers()
    private var offerAtLaunch = true
    private let guardian = GuardController()
    private let language = LanguageController()
    private let loginItem = LoginItemController()
    private var item: NSStatusItem!
    private var panel: PanelWindow?
    private var outsideClicks: Any?
    private var closedOutside: ContinuousClock.Instant?
    private var appearance: NSKeyValueObservation?
    private var lidObserver: LidStateObserver?
    private var wake: (any NSObjectProtocol)?
    private var sleep: (any NSObjectProtocol)?
    private var active: (any NSObjectProtocol)?
    private let launched = ContinuousClock.now
    /// macOS opened this copy as a login item.
    private var atLogin = false
    /// What the menu bar shows now. Setting the title makes AppKit announce `effectiveAppearance` again even when it
    /// did not change: without this check the observer and `updateStatusItem` call each other forever (a full core,
    /// about 5 W).
    private var shown: (state: MenuBarState, dark: Bool)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // macOS can launch the app to deliver an action from an already posted notification.
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The open event is current here, not in applicationWillFinishLaunching.
        atLogin = LoginItemDefault.launchedAsLoginItem(NSAppleEventManager.shared().currentAppleEvent)
        if handOverToEarlierCopy() { return }
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        appearance = item.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.updateStatusItem() }
        }
        updates.start()
        let developerID = SparkleController.isDistribution()
        let firstInstall = service.installAtFirstLaunch(developerID: developerID)
        Task { [loginItem, service, atLogin] in
            _ = await firstInstall?.value
            await LoginItemDefault.settle(busy: { service.activity != nil }, sleep: { try? await Task.sleep(for: $0) })
            await loginItem.applyDefaultOnce(allowed: developerID && FanService.canInstall(), atLogin: atLogin)
        }
        store.serviceNotInstalled = { [weak service] in service?.state == .notInstalled }
        service.removed = { [loginItem, weak store] in
            store?.resetLidWatchdog()
            store?.clearPowerHistory()
            Task { await loginItem.serviceRemoved() }
        }
        active = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [loginItem] _ in
            MainActor.assumeIsolated { _ = Task { await loginItem.refresh() } }
        }
        store.onChange = { [weak self] in
            self?.updateStatusItem()
            self?.offerStartupCrash()
            self?.updateOlderService()
            self?.installStagedUpdate()
        }
        report.save = { [weak self] text, name, done in self?.save(text, name: name, done: done) }
        service.endQuiet = { [weak self] in self?.store.endQuiet() }
        updateStatusItem()
        lidObserver = LidStateObserver(hasBattery: store.awake.hasBattery) { [weak store] in store?.lidChanged($0) }
        if let lidObserver {
            store.readLidState = { [weak lidObserver] in lidObserver?.closed }
            store.lidChanged(lidObserver.closed)
        }
        store.start()
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // On the main queue: handled now, before the next tick, and before the Mac sleeps for willSleep.
            MainActor.assumeIsolated {
                self?.updateDecision.wake()
                self?.stagedDecision.wake()
                self?.store.lidChanged(self?.lidObserver?.closed)
                self?.store.didWake()
            }
        }
        sleep = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.willSleep() }
        }
        guardian.refresh()
        if store.lidRequests != 0 && panel?.isVisible != true { showPanel() }
        MaxCoolingNotice.requestPermission { [weak store] in
            Task { @MainActor in store?.lidGuardPermissionChanged() }
        }
        CallNotice.register()
        // A question an earlier run left in Notification Center: nothing is waiting for its answer now.
        CallNotice.withdraw()
        updates.announceInstalledUpdate()
        if !crashes.disabled {
            Task { [diagnosticSources] in
                let incidents = await Task.detached(priority: .utility) { CrashIncident.discover(diagnosticSources) }.value
                crashes.load(incidents)
                offerStartupCrash()
            }
        }
    }

    /// Another Fan Monitor with this bundle id started first: open its panel and quit before adding a menu bar item.
    /// A copy started by a language change replaces the running one on purpose, which quits once this one is up.
    private func handOverToEarlierCopy() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !CommandLine.arguments.contains(SingleInstance.replacingArgument) else { return false }
        func copy(_ app: NSRunningApplication) -> SingleInstance.Copy {
            SingleInstance.Copy(
                pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                launched: app.launchDate ?? SingleInstance.startTime(of: app.processIdentifier))
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }.map(copy)
        guard let earlier = SingleInstance.earlier(than: copy(.current), among: running),
              let app = NSRunningApplication(processIdentifier: earlier.pid), !app.isTerminated,
              app.bundleIdentifier == bundleID, let url = app.bundleURL else { return false }
        AppLog.launch.notice("another copy is running, pid \(earlier.pid, privacy: .public): quitting")
        // Opening a running app sends it a reopen event: it shows its panel (applicationShouldHandleReopen).
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
        return true
    }

    /// Fan Monitor opened again (from Finder, Spotlight or a second copy): it has no window, so it shows its panel.
    /// Not right after launch: a second login item for the same app arrives as a reopen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let shows = SingleInstance.reopenShowsPanel(since: ContinuousClock.now - launched)
        if !shows { AppLog.launch.notice("reopen right after launch: panel not shown") }
        if shows, item != nil, panel?.isVisible != true { showPanel() }
        return false
    }

    @ObservationIgnored private var updateDecision = ServiceUpdateDecision()

    private func updateOlderService() {
        let inputs = ServiceUpdateDecision.Inputs(
            link: store.model.link, status: store.currentStatus, fromBeforeWake: store.statusFromBeforeWake,
            callIdle: store.callIdle, quietHeld: store.quietHeld, microphoneRead: store.microphoneRead,
            microphoneReadable: store.hasMicrophoneReading, inCall: store.inCall, manualSent: store.manualSent, app: .bundle)
        let (line, start) = updateDecision.step(inputs, now: .now)
        if let line { AppLog.service.notice("\(line, privacy: .public)") }
        guard start else { return }
        service.updateAutomatically { [weak self] in
            guard let self else { return false }
            return updateDecision.allows(
                FancurveStatus.load(now: .now), callIdle: store.callIdle, manualSent: store.manualSent, app: .bundle, now: .now)
        }
    }

    @ObservationIgnored private var stagedDecision = StagedUpdateDecision()

    /// At each status while Sparkle holds a downloaded update: install it and relaunch at a quiet moment.
    private func installStagedUpdate() {
        guard updates.hasStagedUpdate else {
            stagedDecision = StagedUpdateDecision()
            return
        }
        let inputs = StagedUpdateDecision.Inputs(
            automatic: updates.settings.preferences.automatic, panelOpen: panel?.isVisible == true,
            status: store.currentStatus, fromBeforeWake: store.statusFromBeforeWake, callIdle: store.callIdle,
            quietHeld: store.quietHeld, microphoneRead: store.microphoneRead, manualSent: store.manualSent)
        let (line, install) = stagedDecision.step(inputs, now: .now)
        if let line { AppLog.updates.notice("\(line, privacy: .public)") }
        if install { updates.installStaged() }
    }

    /// "Quiet Fans" or "Not Now" on the call notification, "Stay Quiet" on the one at its end; a click on either
    /// notification itself opens the panel.
    /// "Don’t Show Again" on the update notification. A click on the charger notification opens the Battery tab.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let category = response.notification.request.content.categoryIdentifier
        let action = response.actionIdentifier
        if category == UpdatedNotice.category {
            await MainActor.run { updates.answerNotice(action: action) }
            return
        }
        if category == LidGuardNotice.category {
            if let answer = LidGuardNotice.answer(action: action),
               let question = response.notification.request.content.userInfo[LidGuardNotice.questionKey] as? Double {
                await store.answerLidGuard(answer, question: question)
            } else if action == UNNotificationDefaultActionIdentifier {
                await MainActor.run {
                    store.openLid()
                    if item != nil && panel?.isVisible != true { showPanel() }
                }
            }
            return
        }
        if category == ChargerNotice.category {
            guard action == UNNotificationDefaultActionIdentifier else { return }
            await MainActor.run {
                store.openBattery()
                if panel?.isVisible != true { showPanel() }
            }
            return
        }
        guard category == CallNotice.category || category == CallNotice.endCategory else { return }
        await MainActor.run {
            if category == CallNotice.endCategory, action == CallNotice.stay {
                store.answerEnd(stay: true)
            } else if category == CallNotice.category, let quiet = CallNotice.answer(action: action) {
                store.answerCall(quiet)
            } else if action == UNNotificationDefaultActionIdentifier, panel?.isVisible != true {
                showPanel()
            }
        }
    }

    /// Show the banner even while the panel has the keyboard.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    private func updateStatusItem() {
        guard let button = item.button else { return }
        let state = store.model.menu, dark = MenuBarLabel.isDark(button)
        switch MenuBarLabel.change(from: shown, to: state, dark: dark) {
        case .none: return
        case .describe: MenuBarLabel.describe(state, on: button)
        case .redraw: MenuBarLabel.apply(state, to: button)
        }
        shown = (state, dark)
    }

    @objc private func togglePanel() {
        switch PanelClicks.toggle(visible: panel?.isVisible == true, closedOutside: closedOutside, now: .now) {
        case .open:
            if PanelClicks.badgeDestination(store.model.menu) == .battery { store.openBattery() }
            showPanel()
        case .close: closePanel()
        case .stay: break
        }
    }

    private var canShowCrash: Bool {
        crashes.waiting && store.hasMicrophoneReading && store.sheet == nil && report.sheet == nil && !donation.showing
            && !UserBusy.now(inCall: store.inCall)
    }

    private func offerStartupCrash() {
        guard offerAtLaunch, canShowCrash else { return }
        if panel?.isVisible == true {
            crashes.present(busy: false)
            offerAtLaunch = false
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let button = item.button, let anchor = button.window else { return }
        // After ⌘H the app's windows stay hidden until it is shown again.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let size = PanelView.size
        let screen = (anchor.screen ?? NSScreen.main)?.visibleFrame ?? anchor.frame
        let x = min(max(anchor.frame.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        panel.setFrame(NSRect(x: x, y: anchor.frame.minY - 8 - size.height, width: size.width, height: size.height), display: true)
        if canShowCrash {
            crashes.present(busy: false)
            offerAtLaunch = false
        }
        donation.panelOpened(sheetOpen: store.sheet != nil || crashes.showing != nil, menu: store.model.menu, busy: UserBusy.now(inCall: store.inCall))
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        store.setPanelOpen(true)
        // Seen at once, even when it closes again before the next status: each opening restarts the 2 minutes.
        installStagedUpdate()
        service.panelOpened()
        guardian.refresh()
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let left = event.type == .leftMouseDown, point = event.locationInWindow
            Task { @MainActor in
                guard let self, self.panel?.isVisible == true,
                      PanelClicks.closesPanel(left: left, at: point, item: self.item.button?.window?.frame) else { return }
                self.closePanel()
                self.closedOutside = .now
            }
        }
        // The button drops its highlight on mouse up: set it again afterwards, while the panel is open.
        DispatchQueue.main.async { [weak self] in
            if self?.panel?.isVisible == true { self?.item.button?.highlight(true) }
        }
    }

    private func closePanel() {
        panel?.orderOut(nil)
        item.button?.highlight(false)
        store.setPanelOpen(false)
        donation.panelClosed()
        service.panelClosed()
        report.close()
        crashes.dismiss()
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
    }

    private func makePanel() -> PanelWindow {
        let panel = PanelWindow(
            contentRect: NSRect(origin: .zero, size: PanelView.size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        // Saving a report activates the app: a panel that hid on the next switch would skip closePanel.
        panel.hidesOnDeactivate = false
        panel.onCancel = { [weak self] in self?.closePanel() }
        let host = NSHostingView(rootView: PanelHost(
            store: store, donation: donation, updates: updates, closePanel: { [weak self] in self?.closePanel() },
            service: service, report: report, crashes: crashes, guardian: guardian, language: language, loginItem: loginItem))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }

    /// The save panel for the report. The panel floats at menu level, where it would cover the save panel and its
    /// menus, so it drops to a normal window until the save panel closes; the app comes forward to show it.
    private func save(_ text: String, name: String, done: @escaping @MainActor (Result<Bool, any Error>) -> Void) {
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.plainText]
        savePanel.nameFieldStringValue = name
        savePanel.canCreateDirectories = true
        panel?.level = .normal
        NSApp.activate()
        savePanel.begin { [weak self] response in
            if let panel = self?.panel {
                panel.level = .popUpMenu
                if panel.isVisible { panel.makeKeyAndOrderFront(nil) }
            }
            guard response == .OK, let url = savePanel.url else { return done(.success(false)) }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                done(.success(true))
            } catch {
                done(.failure(error))
            }
        }
        savePanel.orderFrontRegardless()
        savePanel.makeKey()
    }

    /// ⌘H: the panel closes as with Esc, so its click monitor and its fast readings stop too.
    func applicationWillHide(_ notification: Notification) {
        if panel?.isVisible == true { closePanel() }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        lidObserver = nil
        store.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
