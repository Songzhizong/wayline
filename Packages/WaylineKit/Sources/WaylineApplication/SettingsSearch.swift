import Foundation
import WaylineDomain

public enum SettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case general = "通用", appearance = "外观", proxy = "本地代理", capture = "网络接管"
    case core = "内核设置", testing = "测速与检测", advanced = "高级", about = "关于"
    public var id: Self { self }
    public var draftPage: SettingsDrafts.Page? { SettingsDrafts.Page(rawValue: rawValue) }
}

public struct SettingItem: Identifiable, Sendable {
    public let id: SettingID
    public let category: SettingsCategory
    public let group: String
    public let title: String
    fileprivate let words: [String]
    fileprivate let context: String

    public var localizedGroup: String { Bundle.main.localizedLabel(group, table: "Settings") }

    private let englishTitle: String
    private static let english = Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))

    public func globalMatch(_ query: GlobalSearchQuery) -> GlobalSearchQuery.Match? {
        ([englishTitle] + words).compactMap(query.match).min { $0.rawValue < $1.rawValue }
    }

    private init(_ id: SettingID, _ category: SettingsCategory, _ group: String, _ title: String, _ aliases: String = "") {
        self.id = id
        self.category = category
        self.group = group
        self.title = Bundle.main.localizedLabel(title, table: "Settings")
        let localizedGroup = Bundle.main.localizedLabel(group, table: "Settings")
        let localizedCategory = NSLocalizedString(category.rawValue, comment: "")
        englishTitle = Self.english?.localizedLabel(title, table: "Settings") ?? title
        words = ([self.title, title] + aliases.split(separator: " ").map(String.init)).map(normalize)
        context = normalize(category.rawValue + group + localizedCategory + localizedGroup)
    }

    public static let all: [Self] = [
        .init(.login, .general, "启动行为", "登录时自动启动", "开机自启 开机启动 登录项"),
        .init(.silent, .general, "启动行为", "静默启动", "后台运行"),

        .init(.language, .general, "启动行为", "界面语言", "语言切换 跟随系统 简体中文 英文 英语 English Language System Default"),

        .init(.dock, .general, "窗口与 Dock", "Dock 图标", "程序坞 程序坞图标 隐藏Dock 后台运行 窗口关闭 应用切换 ⌘Tab 始终显示 仅在管理窗口打开时显示 始终隐藏"),

        .init(.startup, .general, "代理运行", "启动时的代理状态", "启动策略 启动时自动运行代理 自动启动代理 保持停止 仅运行本地代理 恢复上次状态"),

        .init(.confirmQuit, .general, "代理运行", "退出前确认", "退出确认 不再询问 ⌘Q Quit"),

        .init(.appearanceDefaults, .appearance, "外观", "恢复外观默认设置", "恢复默认设置 重置外观"),
        .init(.scheme, .appearance, "界面与流量", "外观模式", "跟随系统 浅色 深色 主题"),
        .init(.transparency, .appearance, "界面与流量", "降低透明度"),
        .init(.bits, .appearance, "界面与流量", "流量计量方式", "字节 比特 流量单位"),
        .init(.scale, .appearance, "界面与流量", "网速显示单位", "KB/s MB/s 自动"),

        .init(.cat, .appearance, "菜单栏", "显示猫咪状态图标"),
        .init(.rates, .appearance, "菜单栏", "显示实时网速"),
        .init(.rateStyle, .appearance, "菜单栏", "网速显示样式", "单行 双行"),
        .init(.refresh, .appearance, "菜单栏", "刷新间隔"),
        .init(.hideRates, .appearance, "菜单栏", "停止代理时隐藏网速"),
        .init(.mode, .appearance, "菜单栏", "显示当前路由模式"),
        .init(.node, .appearance, "菜单栏", "显示默认代理节点", "当前代理节点"),


        .init(.proxyDefaults, .proxy, "本地代理", "恢复本地代理默认设置", "恢复默认设置 重置本地代理"),
        .init(.ports, .proxy, "本地端口", "检测端口", "端口占用 端口检测 TCP 代理设置 独立端口设置"),
        .init(.mixed, .proxy, "本地端口", "混合代理端口", "mixed-port 混合端口 HTTP SOCKS5"),
        .init(.http, .proxy, "本地端口", "HTTP 独立端口", "http-port"),
        .init(.socks, .proxy, "本地端口", "SOCKS5 独立端口", "socks-port"),
        .init(.keepLocal, .proxy, "本地端口", "关闭接管后保留本地代理服务", "仅本地代理"),

        .init(.terminal, .proxy, "本机代理地址", "复制终端代理命令"),
        .init(.webAddress, .proxy, "本机代理地址", "HTTP 代理地址"),
        .init(.socksAddress, .proxy, "本机代理地址", "SOCKS5 代理地址"),

        .init(.lan, .proxy, "局域网访问", "允许局域网连接", "allow-lan"),
        .init(.lanAddress, .proxy, "局域网访问", "局域网代理地址", "当前网络 本机IP IPv4 Wi-Fi LAN"),
        .init(.auth, .proxy, "局域网访问", "代理认证", "身份验证 用户名 密码 凭据 凭据丢失 认证失败 Authentication"),

        .init(.capture, .capture, "网络接管", "接管方式", "系统代理 TUN模式"),
        .init(.reapply, .capture, "接管方式", "网络恢复或切换时自动重新接管", "网络变化 断网 重连 系统代理 TUN"),

        .init(.bypassLAN, .capture, "代理绕过列表", "绕过局域网", "局域网直连 LAN TUN 系统代理例外"),
        .init(.simple, .capture, "代理绕过列表", "忽略简单主机名"),
        .init(.listDefaults, .capture, "代理绕过列表", "恢复默认列表", "恢复默认设置 重置列表 恢复默认绕过列表"),
        .init(.bypass, .capture, "代理绕过列表", "自定义绕过地址", "忽略清单 忽略列表 直连地址 系统代理例外 系统代理绕过 共用绕过列表 TUN 直连偏好 内核直连 DIRECT 分流规则 bypass"),

        .init(.systemDefaults, .capture, "系统代理", "恢复系统代理默认设置", "恢复默认设置 重置系统代理"),
        .init(.system, .capture, "系统代理", "高级协议设置", "代理协议"),
        .init(.systemHTTP, .capture, "系统代理", "HTTP"),
        .init(.systemHTTPS, .capture, "系统代理", "HTTPS"),
        .init(.systemSocks, .capture, "系统代理", "SOCKS5"),
        .init(.services, .capture, "系统代理", "网络服务", "自动选择"),
        .init(.manual, .capture, "系统代理", "手动选择网络服务", "刷新 移除不可用项"),
        .init(.conflict, .capture, "系统代理", "系统代理被其他应用修改时", "冲突处理 提醒我 停止接管该服务"),

        .init(.tunDefaults, .capture, "TUN 模式", "恢复 TUN 默认设置", "恢复默认设置 重置TUN"),
        .init(.autoRoute, .capture, "TUN 模式 · 路由与网卡", "自动配置路由", "auto-route 自动路由"),
        .init(.detect, .capture, "TUN 模式 · 路由与网卡", "自动检测出口网卡", "auto-detect-interface"),

        .init(.dns, .capture, "TUN 模式", "DNS 劫持", "dns-hijack 跟随DNS设置 TCP UDP 53"),
        .init(.ipv6, .capture, "TUN 模式", "IPv6 接管", "跟随内核设置"),

        .init(.stack, .capture, "TUN 模式 · 高级设置", "协议栈", "stack system gvisor mixed 内核默认"),
        .init(.mtu, .capture, "TUN 模式 · 高级设置", "MTU", "字节"),
        .init(.device, .capture, "TUN 模式 · 高级设置", "虚拟接口名称", "device utun 自动分配"),
        .init(.strict, .capture, "TUN 模式 · 高级设置", "严格路由", "strict-route"),
        .init(.included, .capture, "TUN 模式 · 高级设置", "包含接管网段", "包含网段 接管范围 自动路由 CIDR route-address"),
        .init(.excluded, .capture, "TUN 模式 · 高级设置", "排除接管网段", "排除网段 路由排除 OpenVPN 企业VPN 系统路径 自动路由 CIDR route-exclude-address"),

        .init(.kernelDefaults, .core, "内核设置", "恢复全部内核默认设置", "恢复默认设置 恢复全部默认设置 重置内核"),
        .init(.connection, .core, "连接", "启用 IPv6"),
        .init(.tcp, .core, "连接", "TCP 并发连接", "tcp-concurrent"),
        .init(.delay, .core, "连接", "统一延迟计算", "unified-delay"),
        .init(.interface, .core, "连接", "出口网卡", "网络接口 interface-name 自动选择 刷新网卡"),
        .init(.fingerprint, .core, "连接", "默认客户端指纹", "全局客户端指纹 内核默认 global-client-fingerprint chrome safari firefox edge ios android random"),
        .init(.keepAlive, .core, "连接", "启用连接保活", "keep-alive TCP"),
        .init(.idle, .core, "连接", "空闲时间", "keep-alive-idle 连接保活"),
        .init(.interval, .core, "连接", "探测间隔", "keep-alive-interval 连接保活"),

        .init(.process, .core, "流量识别", "进程查找模式", "进程识别 find-process-mode strict always off 自动 按需 始终 关闭"),
        .init(.sniffer, .core, "流量识别", "嗅探模式", "域名嗅探 sniffer domain sniffing"),
        .init(.protocols, .core, "流量识别", "嗅探协议", "HTTP TLS QUIC"),
        .init(.override, .core, "流量识别", "使用嗅探结果覆盖目标地址", "override-destination"),
        .init(.force, .core, "流量识别", "强制嗅探", "force-domain"),
        .init(.skip, .core, "流量识别", "跳过嗅探", "skip-domain"),

        .init(.geoUpdate, .core, "地理数据库", "自动更新", "geo-auto-update GeoIP DB-IP MetaCubeX 检查更新 数据版本"),
        .init(.geoInterval, .core, "地理数据库", "更新间隔", "geo-update-interval"),
        .init(.geoIP, .core, "地理数据库", "GeoIP 下载地址", "自定义下载地址"),
        .init(.geoSite, .core, "地理数据库", "GeoSite 下载地址", "自定义下载地址"),
        .init(.mmdb, .core, "地理数据库", "MMDB 下载地址", "自定义下载地址"),
        .init(.asn, .core, "地理数据库", "ASN 下载地址", "自定义下载地址"),

        .init(.engine, .core, "管理", "本地代理内核", "内核管理 运行状态 版本 架构 重启 停止"),
        .init(.check, .core, "管理", "检查当前草稿", "参数检查 检查配置"),
        .init(.preview, .core, "管理", "查看已保存设置", "脱敏预览"),

        .init(.testingDefaults, .testing, "测速与检测", "恢复测速与检测默认设置", "恢复默认设置 重置测速"),
        .init(.url, .testing, "节点测速", "测速地址", "延迟测试地址 健康检查"),
        .init(.timeout, .testing, "节点测速", "超时时间", "延迟测试"),
        .init(.concurrency, .testing, "通用设置", "并发测速数量", "服务选线 服务检测 并发数量 concurrency service selection"),
        .init(.scope, .testing, "节点测速", "测速范围", "当前方案已选节点 全部节点 收藏节点"),
        .init(.measure, .testing, "节点测速", "测速"),
        .init(.automatic, .testing, "自动测速", "定时测速", "自动测速"),
        .init(.testInterval, .testing, "自动测速", "测速间隔", "自动测速"),
        .init(.launch, .testing, "自动测速", "启动后测速"),
        .init(.network, .testing, "自动测速", "网络变化后重新测速"),
        .init(.fast, .testing, "延迟颜色阈值", "低延迟上限", "延迟颜色阈值"),
        .init(.slow, .testing, "延迟颜色阈值", "高延迟下限", "延迟颜色阈值"),

        .init(.service, .advanced, "系统服务", "Wayline 系统服务", "Helper 授权状态 特权服务 网络恢复"),

        .init(.networkHistory, .advanced, "网络分析", "启用网络分析", "记录网络统计 流量 历史 traffic analytics"),
        .init(.websiteHistory, .advanced, "网络分析", "记录网站访问明细", "域名 IP website"),
        .init(.appLevel, .advanced, "日志与诊断", "应用日志级别", "debug info warning error silent"),
        .init(.kernelLevel, .advanced, "日志与诊断", "内核日志级别", "log-level debug info warning error silent"),
        .init(.disk, .advanced, "日志与诊断", "保存日志到磁盘"),
        .init(.cleanup, .advanced, "日志与诊断", "自动清理过期日志"),
        .init(.retention, .advanced, "日志与诊断", "保留时间"),
        .init(.limit, .advanced, "日志与诊断", "大小上限"),
        .init(.records, .advanced, "日志与诊断", "记录连接历史"),
        .init(.diagnostics, .advanced, "日志与诊断", "本地诊断", "参数诊断 诊断 诊断报告 开始检查 导出脱敏报告"),

        .init(.storage, .advanced, "数据管理", "应用数据", "数据目录 数据占用"),
        .init(.delays, .advanced, "数据管理", "清除测速缓存", "测速记录"),
        .init(.traffic, .advanced, "数据管理", "清除流量图历史", "流量统计"),
        .init(.logs, .advanced, "数据管理", "清除磁盘日志", "清除日志"),

        .init(.backup, .advanced, "备份与恢复", "创建备份", "创建数据备份 导出设置"),
        .init(.restore, .advanced, "备份与恢复", "从备份恢复", "数据备份恢复 导入设置 JSON 设置恢复"),
        .init(.previous, .advanced, "备份与恢复", "恢复上一版", "设置恢复"),
        .init(.reset, .advanced, "备份与恢复", "重置全局设置", "重置应用偏好 设置恢复"),

        .init(.version, .about, "Wayline", "应用版本", "构建号 复制版本信息"),
        .init(.update, .about, "Wayline", "检查更新"),
        .init(.environment, .about, "Wayline", "运行环境", "macOS CPU 架构 WaylineHelper"),
        .init(.changes, .about, "Wayline", "更新记录", "GitHub Releases 发布页"),
        .init(.licenses, .about, "Wayline", "开源许可", "Yams LibYAML DB-IP CC-BY"),
    ]

    private static let index = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    public static subscript(_ id: SettingID) -> Self { index[id]! }
}

private func normalize(_ value: String) -> String {
    value.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
}

public struct SettingsSearch {
    public struct Hit: Identifiable {
        public let item: SettingItem
        public var id: SettingID { item.id }
        public let subtitle: String
        public let level: SettingsDiagnostic.Level?
        public let dirty: Bool
    }

    private var values = [SettingID: [(String, String)]]()
    private let levels: [SettingID: Set<SettingsDiagnostic.Level>]
    private let dirty: Set<SettingsCategory>

    @MainActor public init(drafts: SettingsDrafts, levels: [SettingID: Set<SettingsDiagnostic.Level>] = [:]) {
        self.init(drafts: drafts, levels: levels, changed: drafts.changed)
    }

    @MainActor init(drafts: SettingsDrafts, levels: [SettingID: Set<SettingsDiagnostic.Level>],
                    changed: [SettingsDrafts.Page]) {
        // The kernel diagnostic summarizes only the first error. Index each visible repair.
        var levels = levels
        for timing in KernelSettings.Timing.allCases where drafts.kernel.repairValue(for: timing) != nil {
            levels[timing.field, default: []].insert(.error)
        }
        self.levels = levels
        dirty = Set(changed.compactMap { SettingsCategory(rawValue: $0.rawValue) })
        let proxy = drafts.proxy
        let saved = proxy.store.settings.proxy
        for (id, field, port) in [(SettingID.mixed, proxy.mixed, saved.mixedPort),
                                  (.http, proxy.http, saved.httpPort), (.socks, proxy.socks, saved.socksPort)] {
            values[id] = [(String(port.port), "已保存 \(port.port)")]
            if field.text != String(port.port), let draft = try? field.value() {
                values[id]?.insert((field.text, "草稿 \(draft.port)"), at: 0)
            }
        }
        values[.interface] = drafts.kernel.interfaces.map { (normalize($0), $0) }
    }

    public static func problems(_ issues: [ParameterIssue], dirty: [SettingsDrafts.Page]) -> [Hit] {
        var seen = Set<SettingID>()
        return issues.compactMap { issue in
            guard seen.insert(issue.id).inserted else { return nil }
            let item = SettingItem[issue.id]
            return Hit(item: item, subtitle: issue.message, level: .error,
                       dirty: item.category.draftPage.map(dirty.contains) ?? false)
        }
    }

    public func results(_ text: String, coreName: String = "") -> [Hit] {
        let query = normalize(text)
        guard !query.isEmpty else { return [] }
        let tokens = text.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }.filter { !$0.isEmpty }
        var ranked = [(Int, Hit)]()
        var seenPages = Set<SettingsCategory>()
        for item in SettingItem.all {
            let flags = levels[item.id] ?? []
            let changed = dirty.contains(item.category)
            let extra = values[item.id] ?? []
            var words = item.words + extra.map(\.0)
            if !coreName.isEmpty, item.id == .engine || item.id == .environment {
                words.append(normalize(coreName))
            }
            let rank: Int
            switch query {
            case normalize(SettingsDiagnostic.Level.error.title), normalize(SettingsDiagnostic.Level.warning.title):
                guard flags.contains(where: { normalize($0.title) == query }) else { continue }
                rank = 0
            case normalize(String(localized: "未保存")):
                guard changed, seenPages.insert(item.category).inserted else { continue }
                rank = 0
            case normalize(String(localized: "诊断")):
                guard item.id == .diagnostics else { continue }
                rank = 0
            default:
                if words.first == query { rank = 0 }
                else if words.contains(query) { rank = 1 }
                else if words.contains(where: { $0.hasPrefix(query) }) { rank = 2 }
                else if words.contains(where: { $0.contains(query) }) { rank = 3 }
                else if tokens.allSatisfy({ word in
                    item.context.contains(word) || words.contains(where: { $0.contains(word) })
                }) { rank = 4 }
                else { continue }
            }
            let match = extra.first { value in tokens.contains { value.0.contains($0) } }
            let level = flags.first { normalize($0.title) == query } ?? flags.min { $0.rawValue < $1.rawValue }
            let subtitle = query == normalize(String(localized: "未保存")) ? String(localized: "有未保存的更改", table: "Settings") : match?.1 ?? item.localizedGroup
            ranked.append((rank, Hit(item: item, subtitle: subtitle, level: level, dirty: changed)))
        }
        let hits = ranked.sorted { $0.0 < $1.0 }.map(\.1)
        var result = [Hit]()
        var pages = Set<SettingsCategory>()
        for hit in hits where pages.insert(hit.item.category).inserted {
            result += hits.filter { $0.item.category == hit.item.category }
        }
        return result
    }
}
