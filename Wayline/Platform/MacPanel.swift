import SwiftUI
import WaylineApplication

/// Track only the management window. Sheets, visibility and scene activation
/// do not determine whether the window has been closed.
@MainActor
final class MacPanel: NSObject {
    private weak var window: NSWindow?
    @MainActor @Observable
    final class Activity {
        fileprivate(set) var closed = false
        fileprivate(set) var suspended = false
        fileprivate(set) var occluded = false
        private(set) var retainedPage: Destination?

        func retainPrevious(_ previous: Destination, for next: Destination) {
            switch (previous, next) {
            case (.overview, .proxies), (.proxies, .overview):
                retainedPage = closed ? nil : previous
            default:
                retainedPage = nil
            }
        }

        func releasePage() { retainedPage = nil }
    }

    let activity = Activity()
    private var isOpen = false
    private var cleanup: Task<Void, Never>?
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private let subscriptions: SubscriptionStore
    private let dock: DockPreferences
    private let navigation: SettingsNavigation
    private var createWindow: (() -> Void)?

    init(dock: DockPreferences, navigation: SettingsNavigation, subscriptions: SubscriptionStore) {
        self.subscriptions = subscriptions
        self.dock = dock
        self.navigation = navigation
        super.init()
        pressure.setEventHandler { [weak self] in
            Task { @MainActor in self?.trimMemory() }
        }
        pressure.activate()
    }

    static func setDockVisible(_ visible: Bool) -> Bool {
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return true }
        let front = NSApp.isActive ? NSApp.mainWindow : nil
        guard NSApp.setActivationPolicy(policy) else { return false }
        // Removing the Dock tile can asynchronously deactivate the app after
        // the picker closes. Only watch the current transition, never a later switch.
        if !visible, let front, front.isVisible {
            let restore = Task { @MainActor [weak front] in
                for await _ in NotificationCenter.default.notifications(named: NSApplication.didResignActiveNotification) {
                    guard !Task.isCancelled, let front, front.isVisible, !front.isMiniaturized,
                          !NSApp.isHidden, NSApp.activationPolicy() == .accessory else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    front.makeKeyAndOrderFront(nil)
                    return
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { restore.cancel() }
        }
        return true
    }

    func attach(_ window: NSWindow, open: @escaping () -> Void) {
        guard self.window !== window else { return }
        NotificationCenter.default.removeObserver(self)
        self.window = window
        createWindow = open
        NotificationCenter.default.addObserver(self, selector: #selector(closing),
            name: NSWindow.willCloseNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(opened),
            name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(resignedActive),
            name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(updateOcclusion),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        updateOcclusion()
        opened()
    }

    @objc private func resignedActive() {
        // Only the displayed page needs to participate in the next key-window layout.
        if activity.retainedPage != nil { activity.releasePage() }
    }

    @objc private func updateOcclusion() {
        let occluded = window?.occlusionState.contains(.visible) != true
        if occluded != activity.occluded { activity.occluded = occluded }
    }

    @objc private func opened() {
        guard !isOpen else { return }
        cleanup?.cancel()
        cleanup = nil
        activity.closed = false
        activity.suspended = false
        isOpen = true
        dock.windowChanged(open: true)
    }

    @objc private func closing() {
        // SwiftUI can reopen the same NSWindow without remounting its content.
        isOpen = false
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isOpen else { return }
            self.activity.closed = true
            self.activity.releasePage()
            self.dock.windowChanged(open: false)
            self.cleanup?.cancel()
            self.cleanup = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, !self.isOpen else { return }
                self.trimMemory()
            }
        }
    }

    private func trimMemory() {
        activity.releasePage()
        subscriptions.discardEditingCache()
        if activity.closed && !isOpen { activity.suspended = true }
    }

    var canNavigateFromMenu: Bool { window?.attachedSheet == nil && NSApp.modalWindow == nil }

    func presentFromMenu(_ destination: Destination? = nil) {
        if canNavigateFromMenu, let destination {
            navigation.destination = destination
        }
        if !isOpen && createWindow == nil { navigation.reopen = true }
        else { present() }
    }

    func present(settings: Bool = false, open: (() -> Void)? = nil) {
        // SwiftUI owns the lifetime of closed scenes, including windows AppKit
        // still retains during teardown. Restore those through openWindow.
        let existing = isOpen ? window : nil
        guard existing != nil || open != nil || createWindow != nil else { return }
        if settings && window?.attachedSheet == nil && NSApp.modalWindow == nil {
            navigation.settingsRequested = true
        }
        opened()
        if let window = existing {
            if window.isMiniaturized { window.deminiaturize(nil) }
            // A Dock reopen can arrive after activation. Key status doesn't imply frontmost order.
            window.makeKeyAndOrderFront(nil)
            window.attachedSheet?.makeKeyAndOrderFront(nil)
        } else {
            (open ?? createWindow)?()
        }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    }
}

struct PanelAnchor: NSViewRepresentable {
    @Environment(\.openWindow) private var openWindow
    let panel: MacPanel

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.attach = { [openWindow, weak panel] window in
            panel?.attach(window) { openWindow(id: "main") }
        }
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        var attach: ((NSWindow) -> Void)?
        private let margin = NSTitlebarAccessoryViewController()

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            margin.removeFromParent()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            attach?(window)
            // Reserve 8 pt beyond the toolbar's own inset without widening the glass around icons.
            if window.styleMask.contains(.titled) {
                margin.layoutAttribute = .trailing
                margin.view = NSView(frame: NSRect(x: 0, y: 0, width: 8, height: 1))
                window.addTitlebarAccessoryViewController(margin)
            }
        }
    }
}
