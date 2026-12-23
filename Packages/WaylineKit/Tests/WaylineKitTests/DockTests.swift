import Foundation
import Testing
import WaylineApplication
import WaylineDomain

@Test func dockPreferenceCompatibility() throws {
    typealias General = AppSettings.General
    func decode(_ json: String) throws -> General {
        try JSONDecoder().decode(General.self, from: Data(json.utf8))
    }
    #expect(General().dockIcon == .whenWindowOpen)
    #expect(try decode(#"{"silentLaunch":true}"#).dockIcon == .whenWindowOpen)
    #expect(try decode(#"{"dockIcon":"unknown"}"#).dockIcon == .always)
    for mode in General.DockIcon.allCases {
        var settings = AppSettings()
        settings.general.dockIcon = mode
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: data) == settings)
    }
}

@Test @MainActor func dockVisibilityFollowsWindowOnly() {
    for mode in DockPreferences.Mode.allCases {
        for silent in [false, true] {
            let store = SettingsStore()
            store.update {
                $0.general.silentLaunch = silent
                $0.general.dockIcon = mode
                $0.general.proxyStartup = .localOnly
            }
            let baseline = store.settings
            var visible = false
            let dock = DockPreferences(store: store) { visible = $0; return true }
            dock.windowChanged(open: !silent)
            #expect(visible == (mode == .always || (!silent && mode != .never)))
            dock.windowChanged(open: true)
            #expect(visible == (mode != .never))
            dock.windowChanged(open: false)
            #expect(visible == (mode == .always))
            #expect(store.settings == baseline)
        }
    }
}

@Test @MainActor func dockChangesAndReplacement() {
    let store = SettingsStore()
    var visible = false
    var denied = false
    let dock = DockPreferences(store: store) {
        guard !denied else { return false }
        visible = $0
        return true
    }
    dock.windowChanged(open: true)
    denied = true
    dock.choose(.never)
    #expect(dock.warning != nil)
    #expect(dock.mode == .whenWindowOpen && visible)
    denied = false
    dock.retry()
    #expect(dock.mode == .never && !visible && dock.warning == nil)
    store.update { $0.general.dockIcon = .always }
    dock.refresh()
    #expect(visible)
    dock.windowChanged(open: false)
    #expect(visible)
    dock.choose(.whenWindowOpen)
    #expect(!visible)
}

private struct DockRepository: SettingsRepository {
    let damaged: Bool
    func loadSettings() throws -> AppSettings {
        if damaged { throw SettingsReadFailure.damaged(Data()) }
        return AppSettings()
    }
    func loadState() throws -> SessionState { SessionState() }
    func saveSettings(_ settings: AppSettings, login: ProxyLogin?) throws { throw CocoaError(.fileWriteUnknown) }
    func saveState(_ state: SessionState) throws {}
    func login(_ id: UUID) throws -> ProxyLogin { throw ProxyError.unavailable }
}

@Test @MainActor func dockReadAndWriteFailure() {
    for damaged in [true, false] {
        let store = SettingsStore(repository: DockRepository(damaged: damaged))
        var visible = false
        let dock = DockPreferences(store: store) { visible = $0; return true }
        dock.windowChanged(open: false)
        #expect(visible == damaged)
        dock.windowChanged(open: true)
        dock.choose(.never)
        #expect(visible && dock.mode == .whenWindowOpen)
        #expect(store.loadError != nil || store.errorMessage != nil)
    }
}
