import SwiftUI
import WaylineDomain

struct ProxyProviderForm: View {
    typealias Settings = ProxyProviderSettings
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let row: SourceRow?
    let readOnly: Bool
    @Binding var values: [String:String]
    @Binding var draft: ProxyProviderDraft
    let manage: () -> Void
    @ViewState private var download = false
    @ViewState private var headers = false
    @ViewState private var filters = false
    @ViewState private var overrides = false
    @ViewState private var advanced = false
    @ViewState private var health = false
    @ViewState private var locations = false
    @ViewState private var choices: RuleChoices?
    @ViewState private var references = [String]()
    @ViewState private var dynamic = [String]()
    private var type: String { values["type"] ?? "" }
    private var inline: Bool { type == "inline" }

    private func field(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { next in
            if key == "type" {
                var fields = values
                draft.select(next, fields: &fields)
                values = fields
                headers = false
            } else { values[key] = next }
        })
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.large) {
            if let issue = row?.providerIssue { WaylineNotice(issue, kind: .error) }
            if let warning = row?.providerWarning { WaylineNotice(warning) }
            if row?.conflict == true { WaylineNotice(String(localized: "名称冲突，当前未参与合并。请修改集合名称。", table: "Subscriptions")) }
            if readOnly {
                details
            } else {
                basic
                if type == "http" { remote }
                if type == "file" {
                    DialogSection(title: String(localized: "本地文件")) {
                        DialogField(title: String(localized: "文件路径", table: "Subscriptions"), text: field("path"), prompt: "./providers/local.yaml", secret: true)
                        hint(String(localized: "相对于 Mihomo 工作目录。当前不会打开或监听文件。", table: "Subscriptions"))
                    }
                }
            }
            if inline { payload }
            if !readOnly {
                filterSettings
                overrideSettings
                healthSettings
            }
            if !inline && (!readOnly || row?.payloadCount != 0) { payload }
            if values["ageDigest"] != nil { WaylineNotice(String(localized: "已配置 age 密钥，仅在 YAML 中管理。", table: "Subscriptions"), kind: .info) }
            if let count = values["expressionCount"] {
                WaylineNotice(String(localized: "包含 \(count) 条高级表达式，可能再次修改节点及拨号依赖。请在 YAML 中核对。", table: "Subscriptions"))
            }
            if !references.isEmpty || !dynamic.isEmpty {
                WaylineDisclosure(title: String(localized: "引用关系 · 指定 \(references.count) 处，动态 \(dynamic.count) 个组", table: "Subscriptions"), expanded: $locations)
                if locations {
                    ForEach(references + dynamic, id: \.self) { Text($0).waylineListRow(.compact, interactive: false) }
                }
            }
            hint(String(localized: "仅保存定义。当前不会下载集合、读取外部文件或执行健康检查。", table: "Subscriptions"))
        }
        .onAppear {
            choices = RuleChoices(document)
            if let row, row.origin != .removed {
                references = document.usages(of: .proxyProviders, indices: [row.id])
                if !row.conflict {
                    let groups = document[.groups].filter { GroupSettings.includes("include-all-providers", $0.values) }
                    dynamic = groups.map { String(localized: "策略组 #\($0.id + 1) · 动态引入全部代理集合", table: "Subscriptions") }
                }
            }
        }
    }

    private var basic: some View {
        DialogSection(title: String(localized: "基本信息", table: "Subscriptions")) {
            DialogField(title: String(localized: "集合名称", table: "Subscriptions"), text: field("provider"), prompt: String(localized: "为代理集合命名", table: "Subscriptions"),
                        secret: row?.title == "••••" || SourcePrivacy.sensitive(values["provider"] ?? ""), autofocus: true)
            WaylineFormField(title: String(localized: "来源类型", table: "Subscriptions"), inline: true) {
                WaylineSegments(title: String(localized: "来源类型", table: "Subscriptions"), values: Settings.sources, selection: field("type")) {
                    Settings.labels[$0] ?? $0
                }
            }
        }
    }

    @ViewBuilder private func outlet(_ key: String, _ label: String, _ prompt: String) -> some View {
        if let choices {
            WaylineSearchPicker(title: label, placeholder: prompt, selection: field(key),
                               sections: [(String(localized: "内置出口"), GroupSettings.builtins + ["GLOBAL"]),
                                          (String(localized: "策略组"), choices.groups), (String(localized: "节点"), choices.nodes)],
                               maskSelection: document.hidesName(values[key] ?? ""),
                               itemLabel: MemberLabel.sourceChoices(choices.nodes))
        }
    }

    @ViewBuilder private var remote: some View {
        DialogSection(title: String(localized: "远程下载")) {
            DialogField(title: String(localized: "下载地址", table: "Subscriptions"), text: field("url"), prompt: String(localized: "HTTPS 链接", table: "Subscriptions"), secret: true)
            if values["url"]?.lowercased().hasPrefix("http://") == true { WaylineNotice(String(localized: "明文 HTTP 可能暴露下载地址和请求头。", table: "Subscriptions")) }
            ProviderQuantity(title: String(localized: "自动更新"), raw: field("interval"), time: true)
            outlet("proxy", String(localized: "下载代理", table: "Subscriptions"), String(localized: "跟随内核路由", table: "Subscriptions"))
            if (values["path"] ?? "").isEmpty, let url = values["url"], !url.isEmpty,
               document[.proxyProviders].contains(where: {
                   $0.id != row?.id && $0.type == "http" && $0.values["url"] == url && ($0.values["path"] ?? "").isEmpty
               }) { WaylineNotice(String(localized: "同一地址会共用自动缓存。请求头或密钥不同时请设置独立路径。", table: "Subscriptions")) }
        }
        WaylineDisclosure(title: String(localized: "更多下载设置", table: "Subscriptions"), expanded: $download)
        if download {
            DialogSection {
                DialogField(title: String(localized: "缓存路径", table: "Subscriptions"), text: field("path"), prompt: String(localized: "留空时按下载地址生成", table: "Subscriptions"), secret: true)
                ProviderQuantity(title: String(localized: "限制下载大小", table: "Subscriptions"), raw: field("size-limit"), time: false)
            }
        }
        WaylineDisclosure(title: String(localized: "请求头（\(NodeHeader.rows(values["header"] ?? "").count) 项）", table: "Subscriptions"), expanded: $headers)
        if headers {
            DialogSection { HeaderFields(rows: NodeHeader.rows(values["header"] ?? ""), field: field("header")) }
        }
    }

    private var payload: some View {
        DialogSection(title: inline ? String(localized: "内联节点", table: "Subscriptions") : String(localized: "备用节点", table: "Subscriptions")) {
            HStack {
                Text((values["payload"] ?? "").isEmpty ? String(localized: "尚未添加节点", table: "Subscriptions") : String(localized: "已配置 \(values["payloadCount"] ?? String(row?.payloadCount ?? 0)) 个节点", table: "Subscriptions"))
                Spacer()
                Button(readOnly ? String(localized: "查看节点", table: "Subscriptions") : String(localized: "管理节点", table: "Subscriptions"), action: manage).buttonStyle(.waylineGhost).controlSize(.small)
            }
            if inline && !readOnly && (values["payload"] ?? "").isEmpty, let backup = draft.backup {
                Button(String(localized: "将备用节点用作内联节点", table: "Subscriptions")) { values["payload"] = backup.0; values["payloadCount"] = backup.1 }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }
            if !inline { hint(String(localized: "备用节点会提前解析，也会应用筛选和节点参数覆写。", table: "Subscriptions")) }
        }
    }

    @ViewBuilder private var filterSettings: some View {
        WaylineDisclosure(title: String(localized: "节点筛选", table: "Subscriptions"), expanded: $filters)
        if filters {
            DialogSection {
                DialogField(title: String(localized: "名称筛选", table: "Subscriptions"), text: field("filter"), prompt: String(localized: "正则表达式", table: "Subscriptions"))
                DialogField(title: String(localized: "排除名称", table: "Subscriptions"), text: field("exclude-filter"), prompt: String(localized: "正则表达式", table: "Subscriptions"))
                hint(String(localized: "按覆写前的名称筛选。多个表达式使用反引号分隔，顺序会影响节点排列。", table: "Subscriptions"))
                let selected = (values["exclude-type"] ?? "").split(separator: "|").map(String.init)
                WaylineFilterMenu(title: String(localized: "排除协议 · \(selected.count) 项", table: "Subscriptions")) {
                    ForEach(Settings.protocols + Set(selected.filter { !Settings.protocols.contains($0.lowercased()) }).sorted(), id: \.self) { proto in
                        Toggle(proto, isOn: Binding(get: { selected.contains { $0.lowercased() == proto.lowercased() } }, set: { on in
                            let next = on ? selected + [proto] : selected.filter { $0.lowercased() != proto.lowercased() }
                            values["exclude-type"] = next.joined(separator: "|")
                        })).waylineCheckbox()
                    }
                }.fixedSize()
            }
        }
    }

    private func flag(_ key: String, _ label: String) -> some View {
        DialogPicker(title: label, selection: field("override." + key), choices: ["", "true", "false"],
                     labels: ["":String(localized: "保持原设置"), "true":String(localized: "强制开启", table: "Subscriptions"), "false":String(localized: "强制关闭", table: "Subscriptions")])
    }

    @ViewBuilder private var overrideSettings: some View {
        WaylineDisclosure(title: String(localized: "节点参数覆写", table: "Subscriptions"), expanded: $overrides)
        if overrides {
            DialogSection(title: String(localized: "名称处理", table: "Subscriptions")) {
                HStack {
                    DialogField(title: String(localized: "前缀", table: "Subscriptions"), text: field("override.additional-prefix"))
                    DialogField(title: String(localized: "后缀", table: "Subscriptions"), text: field("override.additional-suffix"))
                }
                if values["extendedReplacements"] == "true" { hint(String(localized: "替换规则包含扩展字段，请在 YAML 中编辑。", table: "Subscriptions")) }
                else { ProviderReplacements(field: field("override.proxy-name")) }
                hint(String(localized: "先按顺序执行正则替换，再添加前后缀。", table: "Subscriptions"))
            }
            DialogSection(title: String(localized: "连接设置", table: "Subscriptions")) {
                HStack { flag("udp", "UDP"); flag("tfo", "TCP Fast Open") }
                HStack {
                    flag("mptcp", String(localized: "多路径 TCP", table: "Subscriptions"))
                    DialogPicker(title: String(localized: "IP 版本", table: "Subscriptions"), selection: field("override.ip-version"),
                                 choices: [""] + Settings.ipVersions, labels: ["":String(localized: "保持原设置")])
                }
                if values["clearDialer"] != "true" { outlet("override.dialer-proxy", String(localized: "拨号代理", table: "Subscriptions"), String(localized: "保持原设置")) }
                Toggle(String(localized: "清除节点原有的拨号代理", table: "Subscriptions"), isOn: Binding(get: { values["clearDialer"] == "true" }, set: {
                    var fields = values
                    draft.clearDialer($0, fields: &fields)
                    values = fields
                })).waylineCheckbox()
                if values["dialer-proxy"] != nil {
                    outlet("dialer-proxy", String(localized: "集合级拨号代理", table: "Subscriptions"), String(localized: "未指定"))
                    hint(String(localized: "节点参数覆写中的拨号代理具有更高优先级。", table: "Subscriptions"))
                }
                WaylineDisclosure(title: String(localized: "TLS、网络与协议选项", table: "Subscriptions"), expanded: $advanced)
                if advanced {
                    HStack { flag("skip-cert-verify", String(localized: "跳过证书验证", table: "Subscriptions")); flag("udp-over-tcp", "UDP over TCP（SS）") }
                    if values["override.skip-cert-verify"] == "true" { WaylineNotice(String(localized: "跳过验证可能使连接遭到冒充。", table: "Subscriptions")) }
                    DialogField(title: String(localized: "证书验证名称", table: "Subscriptions"), text: field("override.name-cert-verify"))
                    DialogField(title: String(localized: "出口接口", table: "Subscriptions"), text: field("override.interface-name"))
                    HStack {
                        DialogField(title: String(localized: "上行带宽", table: "Subscriptions"), text: field("override.up"), prompt: "10 Mbps")
                        DialogField(title: String(localized: "下行带宽", table: "Subscriptions"), text: field("override.down"), prompt: "50 Mbps")
                    }
                    hint(String(localized: "仅支持对应选项的节点协议会使用这些设置。", table: "Subscriptions"))
                }
            }
        }
    }

    @ViewBuilder private var healthSettings: some View {
        WaylineDisclosure(title: values["health-check.enable"] == "true" ? String(localized: "健康检查 · 已配置", table: "Subscriptions") : String(localized: "健康检查 · 未启用", table: "Subscriptions"), expanded: $health)
        if health {
            DialogSection {
                Toggle(String(localized: "启用健康检查", table: "Subscriptions"), isOn: Binding(get: { values["health-check.enable"] == "true" },
                                                set: { enabled in
                    var fields = values
                    draft.checkHealth(enabled, fields: &fields)
                    values = fields
                })).waylineSwitch(fillsWidth: true)
                if values["health-check.enable"] == "true" {
                    DialogField(title: String(localized: "检查地址", table: "Subscriptions"), text: field("health-check.url"), prompt: String(localized: "HTTPS 链接", table: "Subscriptions"), secret: true)
                    HStack {
                        DialogField(title: String(localized: "间隔（秒）", table: "Subscriptions"), text: field("health-check.interval"), prompt: "300", numeric: true)
                        DialogField(title: String(localized: "超时（毫秒）", table: "Subscriptions"), text: field("health-check.timeout"), prompt: "5000", numeric: true)
                    }
                    DialogField(title: String(localized: "预期状态码", table: "Subscriptions"), text: field("health-check.expected-status"), prompt: String(localized: "* 或 200/204/301-302", table: "Subscriptions"))
                    Toggle(String(localized: "懒惰检查", table: "Subscriptions"), isOn: Binding(get: { values["health-check.lazy"] != "false" },
                                                   set: { values["health-check.lazy"] = String($0) })).waylineSwitch(fillsWidth: true)
                }
                hint(String(localized: "引用此集合的策略组也可能添加检查地址。", table: "Subscriptions"))
            }
        }
    }

    private var details: some View {
        DialogSection(title: String(localized: "集合定义", table: "Subscriptions")) {
            WaylineInfoRow(String(localized: "名称"), value: row?.title ?? "—")
            WaylineInfoRow(String(localized: "来源类型", table: "Subscriptions"), value: Settings.labels[type] ?? String(localized: "未知"))
            if type == "http" {
                WaylineInfoRow(String(localized: "下载地址", table: "Subscriptions"), value: "••••••••")
                WaylineInfoRow(String(localized: "更新间隔"), value: Settings.intervalLabel(values["interval"]))
                WaylineInfoRow(String(localized: "请求头", table: "Subscriptions"), value: String(localized: "\(NodeHeader.rows(values["header"] ?? "").count) 项"))
            }
            if !inline { WaylineInfoRow(String(localized: "路径"), value: values["path"] == nil ? String(localized: "自动生成", table: "Subscriptions") : "••••••••") }
            WaylineInfoRow(String(localized: "健康检查", table: "Subscriptions"), value: values["health-check.enable"] == "true" ? String(localized: "已配置") : String(localized: "未启用"))
            if values["health-check.enable"] == "true" {
                WaylineInfoRow(String(localized: "检查间隔", table: "Subscriptions"), value: (values["health-check.interval"] ?? "0") == "0" ? String(localized: "300 秒", table: "Subscriptions") : (values["health-check.interval"] ?? "") + String(localized: " 秒"))
                WaylineInfoRow(String(localized: "检查超时", table: "Subscriptions"), value: (values["health-check.timeout"] ?? "0") == "0" ? String(localized: "5000 毫秒", table: "Subscriptions") : (values["health-check.timeout"] ?? "") + String(localized: " 毫秒", table: "Subscriptions"))
                WaylineInfoRow(String(localized: "懒惰检查", table: "Subscriptions"), value: values["health-check.lazy"] == "false" ? String(localized: "关闭") : String(localized: "开启"))
            }
            if values["proxy"] != nil { WaylineInfoRow(String(localized: "下载代理", table: "Subscriptions"), value: String(localized: "已指定", table: "Subscriptions")) }
            if values["filter"] != nil || values["exclude-filter"] != nil { WaylineInfoRow(String(localized: "名称筛选", table: "Subscriptions"), value: String(localized: "已配置")) }
            if values["exclude-type"] != nil { WaylineInfoRow(String(localized: "排除协议", table: "Subscriptions"), value: String(localized: "已配置")) }
            let overrides = values.keys.filter { $0.hasPrefix("override.") }
            if !overrides.isEmpty { WaylineInfoRow(String(localized: "节点参数覆写", table: "Subscriptions"), value: String(localized: "\(overrides.count) 项")) }
            if values["override.proxy-name"] != nil {
                WaylineInfoRow(String(localized: "名称替换", table: "Subscriptions"), value: String(localized: "\(Settings.Replacement.decode(values["override.proxy-name"]).count) 条"))
            }
            if !inline { WaylineInfoRow(String(localized: "外部节点数量", table: "Subscriptions"), value: String(localized: "未知")) }
            hint(String(localized: "完整参数可在 YAML 中确认显示后查看。", table: "Subscriptions"))
        }
    }
}

private struct ProviderReplacements: View {
    typealias Replacement = ProxyProviderSettings.Replacement
    @Binding var field: String
    @ViewState private var rows = [Replacement]()
    var body: some View {
        ForEach(rows.indices, id: \.self) { i in
            HStack(alignment: .bottom) {
                DialogField(title: String(localized: "匹配"), text: value(i, \.pattern), prompt: String(localized: "正则表达式", table: "Subscriptions"))
                DialogField(title: String(localized: "替换为"), text: value(i, \.target), prompt: String(localized: "可留空"))
                Button("上移", systemImage: "arrow.up") { rows.swapAt(i, i-1) }.disabled(i == 0)
                    .buttonStyle(.waylineIcon).controlSize(.small).help("上移")
                Button("下移", systemImage: "arrow.down") { rows.swapAt(i, i+1) }.disabled(i+1 == rows.count)
                    .buttonStyle(.waylineIcon).controlSize(.small).help("下移")
                Button("删除", systemImage: "minus.circle", role: .destructive) { rows.remove(at: i) }
                    .buttonStyle(.waylineIcon).controlSize(.small).help("删除")
            }
        }
        Button(String(localized: "添加名称替换", table: "Subscriptions"), systemImage: "plus") { rows.append(Replacement()) }
            .buttonStyle(.waylineGhost).controlSize(.small)
            .onAppear { rows = Replacement.decode(field) }
            .onChange(of: rows) { field = Replacement.field(rows) }
    }

    private func value(_ i: Int, _ key: WritableKeyPath<Replacement,String>) -> Binding<String> {
        Binding(get: { rows.indices.contains(i) ? rows[i][keyPath: key] : "" },
                set: { if rows.indices.contains(i) { rows[i][keyPath: key] = $0 } })
    }
}
