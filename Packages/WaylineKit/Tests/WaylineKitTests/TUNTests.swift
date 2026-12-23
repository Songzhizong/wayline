import Foundation
import Testing
import WaylineApplication
import WaylinePersistence
import WaylineDomain

@Test func tunNetworks() throws {
    let settings = TUNSettings()
    let value = try settings.validated(mtuText: "1280", included: "0.0.0.0/0\n::/0",
        excluded: " 10.0.0.0/8 \r\n\nfd00::/8\nFD00:0:0::/8\n192.0.2.1/32\n::1/128")
    #expect(value.routeAddress == ["0.0.0.0/0", "::/0"])
    #expect(value.routeExcludeAddress == ["10.0.0.0/8", "fd00::/8", "192.0.2.1/32", "::1/128"])
    for invalid in ["192.0.2.1/24", "10.0.0.0/33", "203.0.113.4", "::/129", "1::2/64", "a/b", "::/-1", "fe80::%en0/10"] {
        #expect(throws: TUNSettings.Issue.self) {
            try settings.validated(mtuText: "1500", included: invalid, excluded: "")
        }
    }
    #expect(throws: TUNSettings.Issue.self) {
        try settings.validated(mtuText: "1500", included: "FD00::/8", excluded: "fd00::/8")
    }
}

@Test @MainActor func tunRoundTrip() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"{"schemaVersion":1,"captureMode":"系统代理"}"#.utf8).write(to: root.appending(path: "settings.json"))
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let editor = TUNEditor(store: store)
    #expect(editor.draft == TUNSettings())
    for invalid in ["", "abc", "1279", "65536"] {
        editor.mtu = invalid
        #expect(editor.issue != nil)
        editor.save()
        #expect(store.settings.tun == TUNSettings())
    }
    editor.mtu = "1400"
    editor.draft.device = "en0"
    #expect(editor.issue != nil)
    editor.draft.device = "utun8"
    editor.draft.stack = .mixed
    editor.draft.dnsHijack = .tcpAndUDP
    editor.draft.ipv6 = .disabled
    editor.draft.strictRoute = true
    editor.excluded = "192.168.0.0/16"
    store.update { $0.systemProxy.socks = true }
    editor.save()
    let reopened = try files.loadSettings()
    #expect(!editor.changed)
    #expect(reopened.tun == editor.draft)
    #expect(reopened.tun.mtu == 1400)
    #expect(reopened.systemProxy.socks)
    #expect(reopened.captureMode == "系统代理")
    editor.load(TUNSettings())
    editor.save()
    #expect(try files.loadSettings().tun == TUNSettings())
}
