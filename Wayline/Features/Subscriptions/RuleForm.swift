import SwiftUI
import UniformTypeIdentifiers
import WaylineDomain

struct RuleForm: View {
    @Environment(\.wayline) private var theme
    @Binding var draft: RuleDraft
    let choices: RuleChoices
    let document: SourceDocument
    let selectLogic: (String) -> Void
    @ViewState private var fileError: String?

    var body: some View {
        DialogSection(title: String(localized: "匹配条件")) {
            WaylineSearchPicker(title: String(localized: "规则类型", table: "Subscriptions"), placeholder: String(localized: "请选择"), selection: Binding(
                get: { draft.base },
                set: { key in
                    if RuleSettings.logic.contains(key) { selectLogic(key) }
                    else { draft.select(key) }
                }), sections: RuleSettings.sections, labels: RuleSettings.labels, allowEmpty: false)
            if RuleSettings.ip.contains(draft.base) {
                WaylineFormField(title: String(localized: "匹配方向", table: "Subscriptions"), inline: true) {
                    WaylineSegments(title: String(localized: "匹配方向", table: "Subscriptions"), values: [false, true], selection: $draft.source) { $0 ? String(localized: "来源 IP", table: "Subscriptions") : String(localized: "目标 IP") }
                }
            }
            payload
            if draft.type == "RULE-SET" {
                Toggle(String(localized: "按来源方向匹配", table: "Subscriptions"), isOn: $draft.source).waylineCheckbox()
            }
            if !draft.source && (RuleSettings.ip.contains(draft.base) || draft.type == "RULE-SET") {
                Toggle(String(localized: "不主动解析域名", table: "Subscriptions"), isOn: $draft.noResolve).waylineCheckbox()
                hint(String(localized: "仅影响 IP 匹配。若已有目标 IP，仍可能命中。", table: "Subscriptions"))
            }
        }
        RuleTarget(choices: choices, target: $draft.target)
        DialogSection(title: String(localized: "规则预览", table: "Subscriptions")) { RulePreview(text: draft.text) }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
    }

    @ViewBuilder private var payload: some View {
        switch draft.base {
        case "MATCH": hint(String(localized: "匹配所有此前未命中的连接。", table: "Subscriptions"))
        case "NETWORK":
            WaylineFormField(title: String(localized: "网络协议"), inline: true) {
                WaylineSegments(title: String(localized: "网络协议"), values: ["TCP", "UDP"],
                                selection: Binding(get: { draft.payload.uppercased() }, set: { draft.payload = $0 })) {
                    $0
                }
            }
        case "RULE-SET":
            WaylineSearchPicker(title: String(localized: "规则集"), placeholder: String(localized: "请选择"), choices: choices.providers,
                               selection: $draft.payload, allowEmpty: false)
            if let row = document[.ruleProviders].first(where: { $0.title == draft.payload }) {
                hint(row.detail)
            }
            hint(String(localized: "仅检查本地定义，未展开外部规则内容。", table: "Subscriptions"))
        case "IN-TYPE":
            WaylineFilterMenu(title: String(localized: "选择入站类型", table: "Subscriptions")) {
                ForEach(RuleSettings.inbound, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: {
                        draft.payload.split(separator: "/").contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == name }
                    }, set: { on in
                        var items = draft.payload.split(separator: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        items.removeAll { $0.uppercased() == name }
                        if on { items.append(name) }
                        draft.payload = items.joined(separator: "/")
                    })).waylineCheckbox()
                }
            }
            DialogField(title: String(localized: "入站类型", table: "Subscriptions"), text: $draft.payload, prompt: "HTTP/SOCKS/TUN")
        default:
            if draft.type.hasPrefix("PROCESS-") { processOptions }
            DialogField(title: RuleSettings.labels[draft.base] ?? String(localized: "匹配内容", table: "Subscriptions"), text: $draft.payload,
                        prompt: prompt, secret: draft.type == "IN-USER")
            if draft.base == "IP-SUFFIX" { hint(String(localized: "按 IP 地址末尾的指定位数匹配。", table: "Subscriptions")) }
            if draft.type == "DSCP" { hint(String(localized: "范围为 0–63，仅适用于 TProxy UDP 入站。", table: "Subscriptions")) }
            if draft.type.hasSuffix("-REGEX") { hint(String(localized: "使用 Mihomo regexp2 语法，未验证内核正则兼容性。", table: "Subscriptions")) }
            if draft.type.hasSuffix("-WILDCARD") { hint(String(localized: "* 匹配任意数量字符，? 匹配单个字符。", table: "Subscriptions")) }
            if draft.type == "PROCESS-PATH", !draft.payload.isEmpty,
               !FileManager.default.fileExists(atPath: draft.payload) { hint(String(localized: "当前找不到此可执行文件。", table: "Subscriptions")) }
        }
    }

    private var prompt: String {
        switch draft.base {
        case "DOMAIN", "DOMAIN-SUFFIX": "example.org"
        case "DOMAIN-KEYWORD": "example"
        case "DOMAIN-WILDCARD": "*.example.org"
        case "DOMAIN-REGEX": #"^api[0-9]{1,3}\.example\.org$"#
        case "IP-CIDR": String(localized: "192.0.2.0/24 或 2001:db8::/32", table: "Subscriptions")
        case "IP-SUFFIX": "0.0.0.8/8"
        case "IP-ASN": "13335"
        case "GEOIP": String(localized: "CN 或 LAN", table: "Subscriptions")
        case "GEOSITE": "cn"
        case "IN-USER", "IN-NAME", "REMATCH-NAME": String(localized: "多个名称用 / 分隔", table: "Subscriptions")
        case "DST-PORT", "SRC-PORT", "IN-PORT": "80/443/8000-8100"
        case "DSCP": "8/16/32-40"
        default: String(localized: "填写匹配条件", table: "Subscriptions")
        }
    }

    private var processOptions: some View {
        let path = draft.type.hasPrefix("PROCESS-PATH")
        let suffix = draft.type.hasSuffix("-REGEX") ? "-REGEX" : draft.type.hasSuffix("-WILDCARD") ? "-WILDCARD" : ""
        return VStack(alignment: .leading) {
            WaylineFormField(title: String(localized: "匹配对象", table: "Subscriptions"), inline: true) {
                WaylineSegments(title: String(localized: "匹配对象", table: "Subscriptions"), values: [false, true], selection: Binding(get: { path }, set: {
                    draft.select(($0 ? "PROCESS-PATH" : "PROCESS-NAME") + suffix)
                })) { $0 ? String(localized: "完整路径", table: "Subscriptions") : String(localized: "进程名称") }
            }
            WaylineFormField(title: String(localized: "匹配方式"), inline: true) {
                WaylineSegments(title: String(localized: "匹配方式"), values: ["", "-WILDCARD", "-REGEX"], selection: Binding(get: { suffix }, set: {
                    draft.select((path ? "PROCESS-PATH" : "PROCESS-NAME") + $0)
                })) { $0 == "" ? String(localized: "精确", table: "Subscriptions") : $0 == "-WILDCARD" ? String(localized: "通配符") : String(localized: "正则", table: "Subscriptions") }
            }
            if suffix.isEmpty {
                HStack {
                    Button(String(localized: "选择应用…", table: "Subscriptions")) { choose(application: true) }
                    Button("选择可执行文件…") { choose(application: false) }
                }.buttonStyle(.waylineGhost).controlSize(.small)
                if let fileError { WaylineNotice(fileError) }
            }
            hint(String(localized: "仅匹配内核识别到的实际进程。辅助进程可能需要单独添加规则。", table: "Subscriptions"))
        }
    }

    private func choose(application: Bool) {
        do {
            guard let executable = try RuleExecutable.choose(application: application) else { return }
            fileError = nil
            draft.payload = draft.type == "PROCESS-PATH" ? executable.path : executable.lastPathComponent
        } catch { fileError = sourceMessage(error) }
    }
}

@MainActor enum RuleExecutable {
    static func choose(application: Bool, returnBundle: Bool = false) throws -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if application { panel.allowedContentTypes = [.applicationBundle] }
        else { panel.treatsFilePackagesAsDirectories = true }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let executable = application ? Bundle(url: url)?.executableURL : url,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw SourceIssue.invalid(String(localized: "无法取得可执行文件，请手动填写。", table: "Subscriptions"))
        }
        return application && returnBundle ? url : executable
    }
}

struct RuleTarget: View {
    let choices: RuleChoices
    @Binding var target: String
    var sub = false
    var body: some View {
        if sub {
            WaylineSearchPicker(title: String(localized: "子规则"), placeholder: String(localized: "请选择"), choices: choices.subRules,
                               selection: $target, allowEmpty: false)
        } else {
            WaylineSearchPicker(title: String(localized: "目标策略", table: "Subscriptions"), placeholder: String(localized: "请选择"), selection: $target,
                               sections: [(String(localized: "常用出口"), Array(RuleChoices.builtins.prefix(3))),
                                          (String(localized: "策略组"), choices.groups), (String(localized: "节点"), choices.nodes),
                                          (String(localized: "其他内置出口", table: "Subscriptions"), Array(RuleChoices.builtins.dropFirst(3)))], allowEmpty: false,
                               itemLabel: MemberLabel.sourceChoices(choices.nodes))
        }
    }
}

struct RulePreview: View {
    let text: String
    @ViewState private var shown = false

    var body: some View {
        if ParsedRule.isSensitive(text) && !shown {
            Button(String(localized: "显示完整规则", table: "Subscriptions")) { shown = true }.buttonStyle(.waylineGhost).controlSize(.small)
        } else {
            Text(verbatim: text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
