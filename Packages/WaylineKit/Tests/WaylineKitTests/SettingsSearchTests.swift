import Testing
import WaylineApplication
import WaylineDomain

@MainActor private func searchDrafts() -> SettingsDrafts {
    SettingsDrafts(store: SettingsStore(), services: { [] }, interfaces: { ["en42"] })
}

@Test @MainActor func settingsCatalogueCoverage() {
    let items = SettingItem.all
    #expect(items.count == Set(items.map(\.id)).count)
    #expect(Set(items.map(\.id)) == Set(SettingID.allCases))
    let search = SettingsSearch(drafts: searchDrafts())
    for category in SettingsCategory.allCases {
        #expect(search.results(category.rawValue).contains { $0.item.category == category })
    }
    for item in items {
        #expect(SettingItem[item.id].title == item.title)
        #expect(search.results(item.title).contains { $0.id == item.id })
    }
}

@Test @MainActor func settingsKeywordRanking() {
    let search = SettingsSearch(drafts: searchDrafts())
    func ids(_ text: String) -> [SettingID] { search.results(text).map(\.id) }
    #expect(ids("ＭＩＸＥＤ＿ＰＯＲＴ") == [.mixed])
    #expect(ids("  auto DETECT_interface ") == [.detect])
    #expect(ids("TUN 直连偏好") == [.bypass])
    #expect(ids("系统代理绕过") == [.bypass])
    #expect(ids("局域网直连") == [.bypassLAN])
    #expect(ids("TUN 路由排除") == [.excluded])
    #expect(ids("OpenVPN") == [.excluded])
    #expect(ids("tun 排除 CIDR") == [.excluded])
    #expect(ids("route-exclude-address") == [.excluded])
    #expect(ids("系统代理 HTTPS").first == .systemHTTPS)
    #expect(ids("HTTP").first == .systemHTTP)
    #expect(ids("IPv6") == [.ipv6, .connection])
    #expect(ids("高级 备份 导入") == [.restore])
    #expect(ids("JSON") == [.restore])
    #expect(ids("导出设置") == [.backup])
    #expect(SettingItem[.reset].group == "备份与恢复")
    #expect(ids("简体中文") == [.language])
    #expect(ids("language") == [.language])
    #expect(ids("程序坞") == [.dock])
    #expect(ids("dock 图标").first == .dock)
    #expect(ids("GitHub Releases") == [.changes])
    #expect(ids("发布页") == [.changes])
    #expect(ids("诊断") == [.diagnostics])
    #expect(ids("内核 静默启动").isEmpty)
    #expect(ids("   ").isEmpty)
    #expect(ids("not-a-setting").isEmpty)
    let hits = ids("端口")
    #expect(hits == ids("端口"))
    #expect(Set(hits).count == hits.count)
}

@Test @MainActor func settingsSearchUsesOnlySafeValues() throws {
    let drafts = searchDrafts()
    drafts.kernel.refresh()
    drafts.proxy.newLogin = try ProxyLogin(username: "hidden-user", password: "hidden-phrase")
    drafts.capture.text = "hidden-bypass"
    drafts.kernel.draft.geo.mmdb = "hidden-url"
    drafts.kernel.force = "hidden-domain"
    drafts.kernel.draft.interfaceName = "hidden-interface"
    drafts.proxy.http.text = "hidden-port"
    let saved = drafts.proxy.mixed.text
    drafts.proxy.mixed.text = "43567"
    let search = SettingsSearch(drafts: drafts)
    #expect(search.results("hidden").isEmpty)
    #expect(search.results("EN42").first?.id == .interface)
    #expect(search.results("43567").first?.subtitle == "草稿 43567")
    #expect(search.results(saved).first?.subtitle == "已保存 \(saved)")
    #expect(search.results("未保存").map(\.item.category) == [.proxy, .capture, .core])
    #expect(drafts.proxy.mixed.text == "43567")
    drafts.discard()
    #expect(SettingsSearch(drafts: drafts).results("未保存").isEmpty)
}

@Test @MainActor func settingsSearchStatusMatchesFields() {
    let drafts = searchDrafts()
    let search = SettingsSearch(drafts: drafts, levels: [.interface: [.warning], .mtu: [.error], .lan: [.info]])
    #expect(search.results("错误").map(\.id) == [.mtu])
    #expect(search.results("警告").map(\.id) == [.interface])
    #expect(search.results("出口网卡").first?.level == .warning)
    #expect(search.results("auto-detect-interface").first?.level == nil)
}

@Test @MainActor func settingsFailureAndDiagnosticShareField() {
    let drafts = searchDrafts()
    func check(_ field: SettingID, _ rule: SettingsDiagnostic.Rule) {
        let row = drafts.diagnosticInput(.combined).evaluate().first { $0.id == rule }
        if let page = SettingItem[field].category.draftPage {
            let failure = drafts.failure(for: page)
            #expect(failure?.field == field)
            do {
                try drafts.save(page)
                Issue.record("单页保存应拒绝无效草稿")
            } catch {
                #expect(error.field == field && error.message == failure?.message)
            }
        }
        #expect(row?.targets.first.map { row?.field(for: $0) } == field)
        do {
            try drafts.saveAll()
            Issue.record("应保留无效草稿")
        } catch {
            #expect(error.field == field)
            #expect(error.page.rawValue == SettingItem[field].category.rawValue)
        }
        #expect(!drafts.changed.isEmpty)
        drafts.discard()
    }
    drafts.proxy.socks.text = "65536"
    check(.socks, .ports)
    drafts.capture.tun.mtu = "100"
    check(.mtu, .tun)
    drafts.capture.tun.excluded = "invalid"
    check(.excluded, .tun)
    drafts.capture.system.draft.automatic = false
    check(.services, .services)
    drafts.kernel.draft.speedTest.timeout = 0
    check(.timeout, .kernel)
    drafts.kernel.draft.geo.asn = "invalid"
    check(.asn, .kernel)
    drafts.kernel.draft.sniffer.mode = .custom
    drafts.kernel.force = "a b"
    check(.force, .kernel)
}

@Test @MainActor func firstBlockingFieldFollowsCurrentPage() throws {
    let drafts = searchDrafts()
    drafts.proxy.http.enabled = true
    drafts.proxy.http.text = drafts.proxy.mixed.text
    drafts.capture.text = "localhost\nbad domain"
    drafts.capture.tun.mtu = "1"
    drafts.kernel.draft.geo.geoIP = "invalid"
    #expect(drafts.failure(for: .proxy)?.field == .http)
    #expect(drafts.failure(for: .capture)?.field == .bypass)
    #expect(drafts.failure(for: .capture)?.message.contains("第 2 行") == true)
    #expect(drafts.failure(for: .core)?.field == .geoIP)
    drafts.capture.text = "localhost"
    #expect(drafts.failure(for: .capture)?.field == .mtu)
    drafts.proxy.http.text = "9081"
    try drafts.save(.proxy)
    #expect(drafts.proxy.store.settings.proxy.httpPort.port == 9081)
    #expect(drafts.changed == [.capture, .core])
    #expect(drafts.failure(for: .proxy) == nil)
    #expect(drafts.proxy.store.settings.kernel.geo.geoIP.isEmpty)
}

@Test @MainActor func defaultActionSearch() {
    let search = SettingsSearch(drafts: searchDrafts())
    let hits = Set(search.results("恢复默认").map(\.id))
    #expect(hits.isSuperset(of: [.appearanceDefaults, .proxyDefaults, .listDefaults,
                                 .systemDefaults, .tunDefaults, .kernelDefaults, .testingDefaults]))
    #expect(search.results("重置列表").first?.id == .listDefaults)
    #expect(search.results("恢复全部默认设置").first?.id == .kernelDefaults)
    #expect(search.results("恢复布局").isEmpty)
}

@Test @MainActor func activeCoreNameIsSearchable() {
    let search = SettingsSearch(drafts: searchDrafts())
    #expect(Set(search.results("examplecore", coreName: "ExampleCore").map(\.id)) == [.engine, .environment])
    #expect(search.results("examplecore", coreName: "Mock").isEmpty)
}

@Test @MainActor func separateTestingDraft() throws {
    let drafts = searchDrafts()
    let editor = drafts.kernel
    let initial = editor.store.settings.kernel
    let display = SettingsPresentation(drafts: drafts)
    #expect(display.results("服务选线").first?.item.category == .testing)
    #expect(SettingItem[.concurrency].category == .testing)
    editor.draft.speedTest.concurrency = 7
    editor.draft.geo.geoIP = "invalid"
    #expect(display.changed == [.core, .testing])
    try drafts.save(.testing)
    #expect(editor.store.settings.kernel.speedTest.concurrency == 7)
    #expect(editor.store.settings.kernel.geo == initial.geo)
    #expect(editor.draft.geo.geoIP == "invalid" && display.changed == [.core])
    editor.draft.speedTest.concurrency = 0
    editor.loadCore(KernelSettings())
    #expect(editor.draft.speedTest.concurrency == 0)
    #expect(display.failure(for: .testing)?.field == .concurrency)
    #expect(display.problems(.testing).contains { $0.field(for: .testing) == .concurrency })
    editor.draft.tcpConcurrent.toggle()
    try drafts.save(.core)
    #expect(editor.store.settings.kernel.speedTest.concurrency == 7)
    #expect(editor.draft.speedTest.concurrency == 0 && display.changed == [.testing])
    editor.draft.speedTest.concurrency = 64
    editor.draft.tcpConcurrent.toggle()
    try drafts.saveAll()
    #expect(display.changed.isEmpty && editor.store.settings.kernel.speedTest.concurrency == 64)
}
