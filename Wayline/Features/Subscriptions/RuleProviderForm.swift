import SwiftUI
import WaylineDomain

struct RuleProviderForm: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let row: SourceRow?
    let readOnly: Bool
    @Binding var values: [String:String]
    @Binding var draft: RuleProviderDraft
    @Binding var report: RuleProviderSettings.Report?
    @ViewState private var expanded = false
    @ViewState private var headers = false
    @ViewState private var backup = false
    @ViewState private var showLocations = false
    @ViewState private var showPath = false
    @ViewState private var choices: RuleChoices?
    @ViewState private var locations = [String]()
    private var type: String { values["type"] ?? "" }
    private var behavior: String { values["behavior"] ?? "" }
    private var format: String { values["format"] ?? "yaml" }
    private var privatePath: Bool {
        let path = values["path"] ?? ""
        return path.hasPrefix("/") || document.hidesName(path)
    }
    private var inline: Bool { type == "inline" }

    private func field(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? (key == "format" ? "yaml" : "") }, set: { value in
            var next = values
            draft.change(key, to: value, fields: &next)
            values = next
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.large) {
            if let issue = row?.providerIssue, readOnly { WaylineNotice(issue, kind: .error) }
            if readOnly { details } else { settings }
            if inline {
                RulePayloadEditor(text: field("payload"), behavior: behavior, readOnly: readOnly, backup: false, report: report)
                    .id(behavior)
            } else {
                if !readOnly { external }
                if !readOnly || !(values["payload"] ?? "").isEmpty {
                    WaylineDisclosure(title: String(localized: "备用规则（\(report?.count ?? 0) 条）", table: "Subscriptions"), expanded: $backup)
                    if !backup, let errors = report?.errors, errors > 0 {
                        WaylineNotice(String(localized: "备用规则有 \(errors) 条错误，请展开检查。", table: "Subscriptions"), kind: .error)
                    }
                    if backup {
                        RulePayloadEditor(text: field("payload"), behavior: behavior, readOnly: readOnly, backup: true, report: report)
                            .id(type + behavior)
                    }
                }
                hint(String(localized: "编辑时不加载外部规则集。应用配置后，内核会按设置加载和更新规则集。", table: "Subscriptions"))
            }
            if !locations.isEmpty {
                WaylineDisclosure(title: String(localized: "引用位置（\(locations.count)）", table: "Subscriptions"), expanded: $showLocations)
                if showLocations {
                    LazyVStack(alignment: .leading) {
                        ForEach(locations, id: \.self) { Text($0).textSelection(.enabled).waylineListRow(.compact, interactive: false) }
                    }
                }
            }
        }
        .onAppear {
            choices = RuleChoices(document)
            if let row, row.origin != .removed { locations = document.usages(of: .ruleProviders, indices: [row.id]) }
        }
        .onChange(of: type) { headers = false; backup = false }
        .task(id: [type, behavior, values["payload"] ?? ""]) {
            report = nil
            let input = values["payload"] ?? ""
            do {
                if !input.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                let result = try await Self.inspect(input, behavior: behavior)
                try Task.checkCancellation()
                report = result
            } catch { /* Superseded by the next text revision. */ }
        }
    }

    nonisolated private static func inspect(_ input: String, behavior: String) async throws -> RuleProviderSettings.Report {
        try RuleProviderSettings.Report.check(input, behavior: behavior)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
    }

    private var settings: some View {
        DialogSection(title: String(localized: "基本信息", table: "Subscriptions")) {
            DialogField(title: String(localized: "规则集名称", table: "Subscriptions"), text: field("provider"), prompt: String(localized: "为规则集命名", table: "Subscriptions"),
                        secret: row?.title == "••••" || document.hidesName(values["provider"] ?? ""), autofocus: true)
            WaylineFormField(title: String(localized: "来源类型", table: "Subscriptions"), inline: true) {
                WaylineSegments(title: String(localized: "来源类型", table: "Subscriptions"), values: RuleProviderSettings.sources, selection: field("type")) {
                    RuleProviderSettings.labels[$0] ?? $0
                }
            }
            HStack {
                DialogPicker(title: String(localized: "匹配方式"), selection: field("behavior"), choices: RuleProviderSettings.behaviors,
                             labels: RuleProviderSettings.labels)
                if !inline {
                    DialogPicker(title: String(localized: "文件格式", table: "Subscriptions"), selection: field("format"),
                                 choices: RuleProviderSettings.formats(behavior), labels: ["yaml":"YAML", "text":"Text", "mrs":"MRS"])
                }
            }
        }
    }

    @ViewBuilder private var external: some View {
        if type == "http" {
            DialogSection(title: String(localized: "远程下载")) {
                DialogField(title: String(localized: "下载地址", table: "Subscriptions"), text: field("url"), prompt: String(localized: "HTTPS 链接", table: "Subscriptions"), secret: true)
                if values["url"]?.lowercased().hasPrefix("http://") == true { WaylineNotice(String(localized: "HTTP 明文传输可能暴露下载地址及请求头。", table: "Subscriptions")) }
                ProviderQuantity(title: String(localized: "自动更新"), raw: field("interval"), time: true)
                if let choices {
                    WaylineSearchPicker(title: String(localized: "下载代理", table: "Subscriptions"), placeholder: String(localized: "未指定"), selection: field("proxy"),
                                       sections: [(String(localized: "内置出口"), ["DIRECT"]), (String(localized: "策略组"), choices.groups), (String(localized: "节点"), choices.nodes)],
                                       maskSelection: document.hidesName(values["proxy"] ?? ""),
                               itemLabel: MemberLabel.sourceChoices(choices.nodes))
                }
            }
        } else {
            DialogSection(title: String(localized: "本地文件")) {
                DialogField(title: String(localized: "文件路径", table: "Subscriptions"), text: field("path"), prompt: "./rules/example.yaml",
                            secret: privatePath)
                hint(String(localized: "路径相对于当前来源的 Providers 目录。仅保存引用，不导入文件。", table: "Subscriptions"))
            }
        }
        WaylineDisclosure(title: String(localized: "高级设置"), expanded: $expanded)
        if expanded {
            DialogSection {
                if type == "http" {
                    DialogField(title: String(localized: "缓存路径（可选）", table: "Subscriptions"), text: field("path"), prompt: String(localized: "仅用于区分缓存，留空时自动生成", table: "Subscriptions"),
                                secret: privatePath)
                    ProviderQuantity(title: String(localized: "限制下载大小", table: "Subscriptions"), raw: field("size-limit"), time: false)
                    WaylineDisclosure(title: String(localized: "自定义请求头", table: "Subscriptions"), expanded: $headers)
                    if headers { HeaderFields(rows: NodeHeader.rows(values["header"] ?? ""), field: field("header")) }
                }
                DialogField(title: String(localized: "Bundle 内部路径（可选）", table: "Subscriptions"), text: field("path-in-bundle"), prompt: "geo/geosite/example.mrs")
            }
        }
    }

    @ViewBuilder private var details: some View {
        DialogSection(title: String(localized: "基本信息", table: "Subscriptions")) {
            WaylineInfoRow(String(localized: "名称"), value: row?.title ?? "—")
            WaylineInfoRow(String(localized: "来源类型", table: "Subscriptions"), value: RuleProviderSettings.labels[type] ?? String(localized: "未知"))
            WaylineInfoRow(String(localized: "匹配方式"), value: RuleProviderSettings.labels[behavior] ?? String(localized: "未知"))
            if !inline { WaylineInfoRow(String(localized: "文件格式", table: "Subscriptions"), value: ["yaml","text","mrs"].contains(format) ? format.uppercased() : String(localized: "未知")) }
        }
        if !inline {
            DialogSection(title: type == "http" ? String(localized: "远程下载") : String(localized: "本地文件")) {
                if type == "http" {
                    WaylineInfoRow(String(localized: "下载地址", table: "Subscriptions"), value: "••••••••")
                    WaylineInfoRow(String(localized: "更新间隔"), value: quantity("interval", suffix: String(localized: " 秒"), empty: String(localized: "不自动更新", table: "Subscriptions")))
                    WaylineInfoRow(String(localized: "下载大小限制", table: "Subscriptions"), value: quantity("size-limit", suffix: " B", empty: String(localized: "不限制", table: "Subscriptions")))
                    let proxy = values["proxy"] ?? String(localized: "未指定")
                    WaylineInfoRow(String(localized: "下载代理", table: "Subscriptions"), value: document.hidesName(proxy) ? "••••" : proxy)
                    WaylineInfoRow(String(localized: "请求头", table: "Subscriptions"), value: String(localized: "\(NodeHeader.rows(values["header"] ?? "").count) 项"))
                }
                if let path = values["path"], !path.isEmpty {
                    Button(showPath ? String(localized: "隐藏文件路径", table: "Subscriptions") : String(localized: "显示文件路径", table: "Subscriptions")) { showPath.toggle() }
                        .buttonStyle(.waylineGhost).controlSize(.small)
                    if showPath { Text(verbatim: path).textSelection(.enabled) }
                } else if type == "http" { WaylineInfoRow(String(localized: "缓存路径", table: "Subscriptions"), value: String(localized: "自动生成", table: "Subscriptions")) }
                if values["path-in-bundle"] != nil { WaylineInfoRow(String(localized: "Bundle 内部路径", table: "Subscriptions"), value: String(localized: "已配置")) }
            }
        }
    }

    private func quantity(_ key: String, suffix: String, empty: String) -> String {
        guard let value = values[key], value != "0" else { return empty }
        return value + suffix
    }
}

struct ProviderQuantity: View {
    let title: String
    @Binding var raw: String
    let time: Bool
    @ViewState private var scale: Int64 = 1
    @ViewState private var number = ""
    @ViewState private var enabled = false
    private var units: [(Int64,String)] {
        if time {
            return [(1, String(localized: "秒")), (60, String(localized: "分钟")),
                    (3600, String(localized: "小时")), (86400, String(localized: "天"))]
        }
        return [(1, "B"), (1024, "KiB"), (1048576, "MiB")]
    }

    var body: some View {
        Toggle(title, isOn: Binding(get: { enabled }, set: { on in
            enabled = on
            update()
        })).waylineCheckbox()
        if enabled {
            HStack(alignment: .bottom) {
                DialogField(title: time ? String(localized: "更新间隔") : String(localized: "最大大小", table: "Subscriptions"), text: Binding(get: { number }, set: {
                    number = $0
                    update()
                }), numeric: true)
                WaylinePicker(title: String(localized: "单位"), selection: Binding(get: { scale }, set: { scale = $0; update() }),
                              choices: units, fillsWidth: false).fixedSize()
            }
        }
        Color.clear.frame(height: 0).onAppear {
            if raw == "invalid" { enabled = true; number = ""; return }
            let value = Int64(raw) ?? 0
            enabled = value > 0
            let initial = enabled ? value : (time ? 86400 : 10485760)
            scale = units.last(where: { initial.isMultiple(of: $0.0) })?.0 ?? 1
            number = String(initial / scale)
        }
    }

    private func update() {
        guard enabled else { raw = "0"; return }
        guard let value = Int64(number), value > 0, value <= Int64.max / scale else { raw = "invalid"; return }
        raw = String(value * scale)
    }
}
