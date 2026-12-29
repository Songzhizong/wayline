import Testing
import WaylineApplication

@Test func globalSearchRanksNamesAndAbbreviations() {
    let query = GlobalSearchQuery(" 代 理 ")
    #expect(query.match("代理") == .exact)
    #expect(query.match("代理组") == .prefix)
    #expect(query.match("系统代理") == .contains)
    #expect(GlobalSearchQuery("系代").match("系统代理") == .fuzzy)
    #expect(GlobalSearchQuery("Ｐrx").match("Proxy") == .fuzzy)
    #expect(GlobalSearchQuery("DNS").match("dns") == .exact)
    #expect(GlobalSearchQuery("  ").match("代理") == nil)
    #expect(GlobalSearchQuery("理代").match("代理") == nil)
    #expect(GlobalSearchQuery("aa").match("a") == nil)
}

@Test func globalSearchResolvesSettingsAliases() {
    #expect(SettingItem[.capture].globalMatch(.init("系统代理")) == .exact)
    #expect(SettingItem[.capture].globalMatch(.init("tun")) == .prefix)
    #expect(SettingItem[.networkHistory].globalMatch(.init("启用网络分析")) == .exact)
    #expect(SettingItem[.networkHistory].globalMatch(.init("记录网络统计")) == .exact)
    #expect(SettingItem[.login].globalMatch(.init("开机启动")) == .exact)
}
