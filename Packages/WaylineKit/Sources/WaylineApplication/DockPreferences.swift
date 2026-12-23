import Observation
import WaylineDomain

@MainActor @Observable
public final class DockPreferences {
    public typealias Mode = AppSettings.General.DockIcon
    private let store: SettingsStore
    private let apply: @MainActor (Bool) -> Bool
    private var windowOpen = false
    private var pending: Mode?
    public private(set) var warning: String?

    public init(store: SettingsStore, apply: @escaping @MainActor (Bool) -> Bool) {
        self.store = store
        self.apply = apply
    }

    public var mode: Mode { store.settings.general.dockIcon }

    public func windowChanged(open: Bool) {
        windowOpen = open
        refresh()
    }

    public func refresh() {
        pending = nil
        _ = updateVisibility(for: mode)
    }

    public func retry() {
        if let pending { choose(pending) } else { refresh() }
    }

    public func choose(_ next: Mode) {
        guard store.loadError == nil, next != mode else { return }
        guard updateVisibility(for: next) else {
            pending = next
            return
        }
        pending = nil
        store.update { $0.general.dockIcon = next }
        if mode != next { refresh() }
    }

    private func updateVisibility(for mode: Mode) -> Bool {
        let visible = store.loadError != nil || mode == .always || (mode == .whenWindowOpen && windowOpen)
        guard apply(visible) else {
            warning = String(localized: "暂时无法更改 Dock 图标显示方式，请稍后重试。", table: "Settings")
            return false
        }
        warning = nil
        return true
    }
}
