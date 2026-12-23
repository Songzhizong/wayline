import Testing
import WaylineApplication
import WaylineDomain

@Test @MainActor func defaultChecksUseRawDrafts() throws {
    let drafts = SettingsDrafts(store: SettingsStore(), services: { [] }, interfaces: { [] })
    let proxy = drafts.proxy
    #expect(proxy.isDefault)
    proxy.http.text = "invalid"
    #expect(!proxy.isDefault)
    proxy.load(ProxySettings())
    proxy.newLogin = try ProxyLogin(username: "test", password: "example")
    #expect(!proxy.isDefault)
    proxy.load(ProxySettings())
    #expect(proxy.isDefault && !proxy.changed)

    drafts.kernel.skip = " "
    drafts.capture.tun.mtu = ""
    #expect(!drafts.kernel.isDefault && !drafts.capture.tun.isDefault)
    drafts.capture.system.draft.http.toggle()
    drafts.capture.text = "example.org"
    drafts.capture.tun.load(TUNSettings())
    #expect(drafts.capture.system.changed && drafts.capture.text != drafts.capture.savedList)
    #expect(drafts.capture.tun.isDefault && !drafts.capture.tun.changed)
    drafts.kernel.load(KernelSettings())
    #expect(drafts.changed == [.capture])
}

@Test @MainActor func restoringDefaultsKeepsSavedValuesUntilCommit() {
    let store = SettingsStore()
    store.update {
        $0.kernel.sniffer.forceDomains = ["example.org"]
        $0.tun.mtu = 1400
        $0.tun.routeAddress = ["192.0.2.0/24"]
        $0.proxy.allowLan = true
    }
    let drafts = SettingsDrafts(store: store, services: { [] }, interfaces: { [] })
    #expect(!drafts.proxy.isDefault && !drafts.kernel.isDefault && !drafts.capture.tun.isDefault)
    drafts.kernel.force = ""
    drafts.capture.tun.mtu = String(TUNSettings().mtu)
    drafts.capture.tun.included = ""
    drafts.proxy.load(ProxySettings())
    #expect(drafts.proxy.isDefault && drafts.kernel.isDefault && drafts.capture.tun.isDefault)
    #expect(drafts.changed == [.proxy, .capture, .core])
    #expect(store.settings.proxy.allowLan && store.settings.tun.mtu == 1400)
    drafts.discard()
    #expect(drafts.changed.isEmpty)
    #expect(drafts.kernel.force == "example.org" && drafts.capture.tun.mtu == "1400")
}
