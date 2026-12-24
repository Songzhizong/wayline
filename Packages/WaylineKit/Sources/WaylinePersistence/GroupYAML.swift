import Foundation
import WaylineDomain
import Yams

enum GroupYAML {
    static let flags: Set<String> = ["include-all", "include-all-proxies", "include-all-providers",
                                     "disable-udp", "hidden", "lazy"]
    static let numbers: Set<String> = ["interval", "timeout", "max-failed-times", "tolerance"]
    static let strings: Set<String> = ["name", "type", "default-selected", "empty-fallback", "strategy",
                                      "hash-key", "filter", "exclude-filter", "exclude-type", "url"]

    // ICU and Mihomo's regexp2 differ. Reject unbalanced delimiters, but
    // preserve engine-specific expressions that ICU alone cannot compile.
    static func filterIssue(_ fields: [String:String], splitPatterns: Bool = true) -> (message: String, blocking: Bool)? {
        var warning = false
        for key in ["filter", "exclude-filter"] {
            guard let text = fields[key], !text.isEmpty else { continue }
            guard text.utf8.count <= 4096 else { warning = true; continue }
            let parts = splitPatterns ? text.components(separatedBy: "\u{60}") : [text]
            for part in parts where !part.isEmpty {
                if (try? NSRegularExpression(pattern: part)) != nil { continue }
                var depth = 0, escaped = false, bracket = false
                for c in part {
                    if escaped { escaped = false; continue }
                    if c == "\\" { escaped = true; continue }
                    if bracket { if c == "]" { bracket = false }; continue }
                    if c == "[" { bracket = true }
                    if c == "(" { depth += 1 }
                    if c == ")" { depth -= 1; if depth < 0 { break } }
                }
                if (depth != 0 || bracket || escaped) && !part.contains("(?x") && !part.contains("(?#") {
                    return (String(localized: "\(key) 的正则表达式存在未配对的括号或转义符。", table: "Subscriptions"), true)
                }
                warning = true
            }
        }
        return warning ? (String(localized: "本机无法验证筛选表达式，请核对 Mihomo 正则语法。", table: "Subscriptions"), false) : nil
    }

    static func updating(_ old: Node?, fields: [String:String]) throws -> Node {
        guard var result = (old ?? [:]).mapping else { throw SourceIssue.invalid(String(localized: "请填写策略组映射。", table: "Subscriptions")) }
        for key in fields.keys.sorted() {
            let field = fields[key] ?? ""
            if field.isEmpty { result[key] = nil }
            else if flags.contains(key) {
                guard Bool(field) != nil else { throw SourceIssue.invalid(String(localized: "请检查策略组开关。", table: "Subscriptions")) }
                result[key] = Node(field)
            } else if numbers.contains(key) {
                guard let n = Int(field), n >= 0 else { throw SourceIssue.invalid(String(localized: "请填写非负整数。", table: "Subscriptions")) }
                result[key] = Node(String(n))
            } else if key == "proxies" || key == "use" {
                result[key] = Node(GroupSettings.list(field).map { Node($0, .implicit, .doubleQuoted) })
            } else {
                result[key] = Node(field, .implicit, .doubleQuoted)
            }
        }
        if let text = result["exclude-type"], text.tag == Tag(.str), let raw = text.string {
            let normalized = GroupSettings.exclusions(raw).joined(separator: "|")
            if raw != normalized { result["exclude-type"] = normalized.isEmpty ? nil : Node(normalized, .implicit, .doubleQuoted) }
        }
        return .mapping(result)
    }

    static func formatIssue(_ node: Node) -> String? {
        var seen = Set<String>()
        for (name, value) in node.mapping ?? [:] {
            guard let key = name.string, seen.insert(key).inserted else { return String(localized: "策略组字段名称无效或重复。", table: "Subscriptions") }
            if flags.contains(key), value.tag != Tag(.bool) || value.bool == nil { return String(localized: "\(key) 应为布尔值。", table: "Subscriptions") }
            if numbers.contains(key), value.tag != Tag(.int) || (value.int ?? -1) < 0 { return String(localized: "\(key) 应为非负整数。", table: "Subscriptions") }
            if strings.contains(key), value.tag != Tag(.str) || value.scalar == nil { return String(localized: "\(key) 应为字符串。", table: "Subscriptions") }
            if key == "expected-status", value.tag != Tag(.str) && value.tag != Tag(.int) { return String(localized: "响应状态码格式错误。", table: "Subscriptions") }
            if key == "proxies" || key == "use" {
                guard let items = value.sequence, items.allSatisfy({ item in
                    guard item.tag == Tag(.str), let text = item.string else { return false }
                    return GroupSettings.validName(text)
                }) else { return String(localized: "\(key) 应为非空名称组成的列表。", table: "Subscriptions") }
            }
        }
        return nil
    }

    static func validStatus(_ text: String) -> Bool {
        if text == "*" { return true }
        let items = text.replacingOccurrences(of: ",", with: "/").components(separatedBy: "/")
        return items.count <= 28 && items.allSatisfy { raw in
            let item = raw.trimmingCharacters(in: .whitespaces)
            let parts = item.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count <= 2, parts.allSatisfy({ $0.count == 3 && (100...599).contains(Int($0) ?? 0) }),
                  let start = parts.first, let end = parts.last else { return false }
            return start <= end
        }
    }

    // Compatible providers are created before group exclusions are applied.
    static func createsProvider(_ fields: [String:String], nodes: [SourceRow]) -> Bool? {
        if !GroupSettings.list(fields["proxies"]).isEmpty { return true }
        guard GroupSettings.includes("include-all-proxies", fields) else { return false }
        if !GroupSettings.includes("include-all-providers", fields), GroupSettings.list(fields["use"]).isEmpty {
            return true // empty-fallback becomes the sole static member
        }
        var uncertain = false
        for node in nodes {
            let match = GroupSettings.matches(fields["filter"] ?? "", node.key(.nodes))
            if match == true { return true }
            if match == nil { uncertain = true }
        }
        return uncertain ? nil : false
    }

    struct Targets {
        let nodes, members, providers: Set<Data>
        let duplicates: Set<String>
        let nodeRows: [SourceRow]
        let links: ConfigurationLinks
        init(_ doc: SourceDocument) {
            var seen = Set(SourceReferences.reserved), repeated = Set<String>()
            for row in doc[.nodes] + doc[.groups] {
                if !seen.insert(row.key(.groups)).inserted { repeated.insert(row.key(.groups)) }
            }
            duplicates = repeated
            nodes = Set((doc[.nodes].map { $0.key(.nodes) } + GroupSettings.builtins).map(\.sourceKey))
            members = nodes.union(doc[.groups].map { $0.key(.groups).sourceKey })
            providers = Set(doc.proxyProviderNames.map(\.sourceKey))
            nodeRows = doc[.nodes]
            links = doc.enabled ? doc.links : ConfigurationLinks()
        }

        func issue(_ row: SourceRow, editing: Bool = false) -> String? {
            if let issue = row.groupIssue { return issue }
            let f = row.values
            let name = row.key(.groups)
            guard GroupSettings.validName(name) else { return String(localized: "策略组名称为空或包含控制字符。", table: "Subscriptions") }
            if duplicates.contains(name) { return String(localized: "名称与节点、其他策略组或内置出口重复。", table: "Subscriptions") }
            if let issue = GroupYAML.filterIssue(f), issue.blocking { return issue.message }
            guard GroupSettings.types.contains(row.type) else {
                return row.type == "relay" ? String(localized: "内核已移除链式策略组，请使用节点的拨号代理。", table: "Subscriptions") : String(localized: "不支持此策略组类型。", table: "Subscriptions")
            }
            let explicit = GroupSettings.list(f["proxies"])
            let allNodes = GroupSettings.includes("include-all-proxies", f)
            let allProviders = GroupSettings.includes("include-all-providers", f)
            let use = GroupSettings.list(f["use"])
            let adjustment = links.groups[name]
            let custom = adjustment?.type == row.type ? adjustment : nil
            let scope = custom?.followDefaults == true ? links.defaults : custom?.custom
            let dynamic = scope.map { !$0.owners.isEmpty } ?? (allNodes || (allProviders ? !providers.isEmpty : !use.isEmpty))
            let remaining = explicit.contains { custom?.removed.contains($0) != true }
            let additions = custom?.additions ?? []
            if !additions.isEmpty && providers.contains(name.sourceKey) { return String(localized: "策略组添加指定成员后与代理集合同名。", table: "Subscriptions") }
            if row.type != "select", additions.contains(where: { $0.hasPrefix("builtin:") || $0.hasPrefix("group:") }) {
                return String(localized: "自动策略组不能添加内置出口或个人策略组。", table: "Subscriptions")
            }
            if additions.isEmpty && (custom?.keepOriginal == false || (!remaining && !dynamic)) {
                return String(localized: "请添加成员或选择可用的代理集合，也可引入全部节点。", table: "Subscriptions")
            }
            if !duplicates.isDisjoint(with: explicit) { return String(localized: "指定成员存在重名，请先检查来源配置。", table: "Subscriptions") }
            let missing = explicit.filter { !members.contains($0.sourceKey) }
            if !missing.isEmpty {
                return String(localized: "有 \(missing.count) 个失效成员，请检查成员列表。", table: "Subscriptions")
            }
            if !allProviders && !providers.isSuperset(of: use.map(\.sourceKey)) { return String(localized: "代理集合不存在。", table: "Subscriptions") }
            if providers.contains(name.sourceKey) && GroupYAML.createsProvider(f, nodes: nodeRows) == true { return String(localized: "策略组与代理集合重名。", table: "Subscriptions") }
            if let fallback = f["empty-fallback"], !fallback.isEmpty && !nodes.contains(fallback.sourceKey) {
                return String(localized: "空组回退出口必须是已有节点或内置出口。", table: "Subscriptions")
            }
            if editing && (Set(explicit.map(\.sourceKey)).count != explicit.count || (!allProviders && Set(use.map(\.sourceKey)).count != use.count)) {
                return String(localized: "请移除重复的成员或代理集合。", table: "Subscriptions")
            }
            if editing, let issue = GroupSettings.incompatible(f) { return issue }
            if row.type == "load-balance" {
                if let strategy = f["strategy"], !GroupSettings.strategies.contains(strategy) { return String(localized: "负载均衡算法无效。", table: "Subscriptions") }
                if let key = f["hash-key"], key != "in-user" || f["strategy"] == "round-robin" { return String(localized: "当前算法不支持该哈希键。", table: "Subscriptions") }
            }
            if row.type == "url-test", let value = f["tolerance"], UInt16(value) == nil { return String(localized: "延迟容差应为 0 至 65535 毫秒。", table: "Subscriptions") }
            if let value = f["expected-status"], !validStatus(value) { return String(localized: "请检查响应状态码，例如 200/204/301-302。", table: "Subscriptions") }
            if editing, let text = f["url"], !text.isEmpty {
                guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
                      url.host != nil else { return String(localized: "请输入完整的 HTTP 或 HTTPS 测试地址。", table: "Subscriptions") }
            }
            return nil
        }
    }
}
