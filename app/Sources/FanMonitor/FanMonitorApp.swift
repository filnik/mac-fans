import AppKit
import SwiftUI
import UserNotifications

@main
struct FanMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene { Settings { EmptyView() } }
}

private struct PanelHost: View {
    let store: MonitorStore
    let donation: DonationAsker
    let service: ServiceController
    var body: some View {
        var actions = store.actions
        actions.donate = { donation.answer($0) }
        actions.service = { service.perform($0) }
        return PanelView(
            model: store.model, history: store.history, data: store.data, sheet: store.sheet, donation: donation.showing,
            notice: store.notice, service: service.model(running: store.model.link != .notRunning), actions: actions)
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
    private let service = ServiceController()
    private var item: NSStatusItem!
    private var panel: PanelWindow?
    private var outsideClicks: Any?
    private var appearance: NSKeyValueObservation?
    /// What the menu bar shows now. Setting the title makes AppKit announce `effectiveAppearance` again even when it
    /// did not change: without this check the observer and `updateStatusItem` call each other forever (a full core,
    /// about 5 W).
    private var shown: (state: MenuBarState, dark: Bool)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        appearance = item.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.updateStatusItem() }
        }
        store.onChange = { [weak self] in self?.updateStatusItem() }
        updateStatusItem()
        store.start()
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
        MaxCoolingNotice.requestPermission()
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
        if let shown, shown.state == state, shown.dark == dark { return }
        shown = (state, dark)
        MenuBarLabel.apply(state, to: button)
    }

    @objc private func togglePanel() {
        if panel?.isVisible == true { closePanel() } else { showPanel() }
    }

    private func showPanel() {
        guard let button = item.button, let anchor = button.window else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let size = PanelView.size
        let screen = (anchor.screen ?? NSScreen.main)?.visibleFrame ?? anchor.frame
        let x = min(max(anchor.frame.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        panel.setFrame(NSRect(x: x, y: anchor.frame.minY - 8 - size.height, width: size.width, height: size.height), display: true)
        donation.panelOpened(sheetOpen: store.sheet != nil, menu: store.model.menu)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        store.setPanelOpen(true)
        service.panelOpened()
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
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
        panel.onCancel = { [weak self] in self?.closePanel() }
        let host = NSHostingView(rootView: PanelHost(store: store, donation: donation, service: service))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
