import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylinePersistence

@Test func proxyEndpoints() throws {
    #expect(ProxySettings.unsetTerminalCommand == "unset http_proxy https_proxy all_proxy")
    var proxy = ProxySettings()
    #expect(proxy.httpAddress == "127.0.0.1:7890")
    #expect(proxy.socksAddress == proxy.httpAddress)
    proxy.httpPort.enabled = true
    #expect(proxy.httpAddress == "127.0.0.1:7891")
    #expect(proxy.terminalCommand == "export http_proxy=http://127.0.0.1:7891 https_proxy=http://127.0.0.1:7891 all_proxy=socks5h://127.0.0.1:7890")
    proxy.httpPort.port = 7890
    #expect(throws: ProxyError.self) { try proxy.validate() }
    proxy.mixedPort.enabled = false
    try proxy.validate()
    #expect(proxy.socksAddress == nil)
    #expect(proxy.terminalCommand == "export http_proxy=http://127.0.0.1:7890 https_proxy=http://127.0.0.1:7890")
    proxy.httpPort.enabled = false
    #expect(proxy.terminalCommand == nil)
    proxy.allowLan = true
    #expect(throws: ProxyError.self) { try proxy.validate() }
    proxy.allowLan = false
    for invalid in [0, -1, 65536] {
        proxy.httpPort.port = invalid
        #expect(throws: ProxyError.self) { try proxy.validate() }
    }
}

@Test @MainActor func settingsPersistence() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root, legacyRates: false)
    let store = SettingsStore(repository: files)
    #expect(!store.settings.appearance.showsRates)
    store.update { $0.appearance.showsNode = true }
    let url = root.appending(path: "settings.json")
    let original = try Data(contentsOf: url)
    var proxy = ProxySettings()
    proxy.mixedPort.port = 8888
    proxy.allowLan = true
    #expect(store.saveProxy(proxy, newLogin: nil))
    #expect(try Data(contentsOf: url.appendingPathExtension("bak")) == original)
    let saved = try Data(contentsOf: url)
    store.updateState { $0.mockProfile = "test" }
    #expect(try Data(contentsOf: url) == saved)
    let reopened = SettingsStore(repository: files)
    #expect(reopened.settings.proxy == proxy)
    #expect(reopened.settings.appearance.showsNode)
    #expect(reopened.state.mockProfile == "test")
    proxy.mixedPort.port = 0
    #expect(!reopened.saveProxy(proxy, newLogin: nil))
    #expect(reopened.settings == store.settings)
    try Data(#"{"schemaVersion":1,"proxy":{"mixedPort":{"port":8880}}}"#.utf8).write(to: url)
    let migrated = try files.loadSettings()
    #expect(migrated.proxy.httpAddress == "127.0.0.1:8880")
    for invalid in [#"{"schemaVersion":2}"#, "{}", "broken"] {
        let bytes = Data(invalid.utf8)
        try bytes.write(to: url)
        let blocked = SettingsStore(repository: files)
        #expect(blocked.loadError != nil)
        blocked.update { $0.proxy.allowLan = true }
        #expect(try Data(contentsOf: url) == bytes)
    }
}

@Test @MainActor func isolatedProxyCredentials() throws {
    let store = SettingsStore()
    let value = UUID().uuidString
    #expect(throws: ProxyError.self) { try ProxyLogin(username: ":", password: value) }
    let login = try ProxyLogin(username: UUID().uuidString, password: value)
    #expect(store.saveProxy(ProxySettings(), newLogin: login))
    #expect(try store.login() == login)
    #expect(!String(decoding: try JSONEncoder().encode(store.settings), as: UTF8.self).contains(value))
    #expect(store.saveProxy(ProxySettings(), newLogin: nil))
    #expect(try store.login() == nil)
}
