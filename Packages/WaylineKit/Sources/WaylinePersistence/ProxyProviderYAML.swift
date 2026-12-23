import CryptoKit
import Foundation
import WaylineDomain
import Yams

enum ProxyProviderYAML {
    typealias Settings = ProxyProviderSettings
    private static let flags: Set<String> = [
        "health-check.enable", "health-check.lazy", "override.tfo", "override.mptcp", "override.udp",
        "override.udp-over-tcp", "override.skip-cert-verify"
    ]
    private static let numbers: Set<String> = [
        "interval", "size-limit", "health-check.interval", "health-check.timeout", "override.routing-mark"
    ]
    private static let strings: Set<String> = [
        "type", "url", "path", "proxy", "filter", "exclude-filter", "exclude-type", "dialer-proxy",
        "health-check.url", "health-check.expected-status", "override.up", "override.down",
        "override.dialer-proxy", "override.name-cert-verify", "override.interface-name", "override.ip-version",
        "override.additional-prefix", "override.additional-suffix"
    ]
    private static func string(_ text: String) -> Node { Node(text, .implicit, .doubleQuoted) }

    private static func number(_ text: String, _ field: String) throws -> Node {
        let scale: Int64 = field.hasSuffix("interval") ? 1_000_000_000 : field.hasSuffix("timeout") ? 1_000_000 : 1
        guard let n = Int64(text), n >= 0, n <= Int64.max / scale else {
            throw SourceIssue.invalid(String(localized: "\(field) 需要范围内的非负整数。", table: "Subscriptions"))
        }
        return Node(String(n))
    }

    private static func read(_ node: Node, prefix: String = "", quotedNumber: inout String?, fields: inout [String:String]) throws {
        guard let mapping = node.mapping else { throw SourceIssue.invalid(String(localized: "集合及其健康检查、节点覆写需要 YAML 映射。", table: "Subscriptions")) }
        var seen = Set<String>()
        for (key, value) in mapping {
            guard let raw = key.string, key.tag == Tag(.str), seen.insert(raw).inserted else {
                throw SourceIssue.invalid(String(localized: "代理集合有重复或无效的字段名。", table: "Subscriptions"))
            }
            guard !raw.contains(".") else { continue }
            let field = prefix + raw
            let invalid = SourceIssue.invalid(String(localized: "请检查 \(field) 的字段类型。", table: "Subscriptions"))
            switch field {
            case "health-check", "override":
                try read(value, prefix: field + ".", quotedNumber: &quotedNumber, fields: &fields)
                if field == "health-check", value["enable"] == nil {
                    throw SourceIssue.invalid(String(localized: "健康检查需要 enable 开关。", table: "Subscriptions"))
                }
            case "header": fields[field] = try ProviderHTTP.read(value)
            case "age-secret-key":
                guard value.tag == Tag(.str) else { throw invalid }
                fields["ageDigest"] = Data(SHA256.hash(data: Data((value.string ?? "").utf8))).base64EncodedString()
            case "override.override-expr":
                guard let expressions = value.sequence, expressions.allSatisfy({
                    $0.tag == Tag(.str) && $0.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                }) else { throw invalid }
                fields["expressionCount"] = String(expressions.count)
                // Restrict inference to single assignments to unrelated fields.
                // A general expression may replace the entire node.
                for entry in expressions {
                    let text = (entry.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let simple = text.range(of: #"^\.(name|udp|tfo|mptcp|skip-cert-verify)\s*\|?=\s*[^|\n]+$"#,
                                            options: .regularExpression) != nil
                    if !simple { fields["dynamicNode"] = "true" }
                }
            case "override.proxy-name":
                guard let list = value.sequence else { throw invalid }
                var replacements = [Settings.Replacement]()
                for (i, entry) in list.enumerated() {
                    guard let map = entry.mapping, Set(map.keys.compactMap(\.string)).count == map.count,
                          entry["pattern"]?.tag == Tag(.str), let pattern = entry["pattern"]?.string,
                          entry["target"]?.tag == Tag(.str), let target = entry["target"]?.string else {
                        throw SourceIssue.invalid(String(localized: "第 \(i + 1) 条名称替换需要 pattern 和 target 字符串。", table: "Subscriptions"))
                    }
                    if map.count > 2 { fields["extendedReplacements"] = "true" }
                    if GroupYAML.filterIssue(["filter":pattern], splitPatterns: false)?.blocking == true {
                        throw SourceIssue.invalid(String(localized: "第 \(i + 1) 条名称替换的正则表达式无效。", table: "Subscriptions"))
                    }
                    replacements.append(.init(pattern: pattern, target: target))
                }
                fields[field] = Settings.Replacement.field(replacements)
            case _ where flags.contains(field):
                guard value.tag == Tag(.bool), let flag = value.bool,
                      ["true", "false"].contains(value.string?.lowercased() ?? "") else { throw invalid }
                fields[field] = String(flag)
            case _ where numbers.contains(field):
                guard let text = value.string else { throw invalid }
                // Mihomo's weak decoder accepts base-0 integers. Only infer
                // decimal strings without leading zeros, never interpret octal as decimal.
                let decimal = value.tag == Tag(.str) && (text == "0" || !text.hasPrefix("0"))
                guard value.tag == Tag(.int) || decimal else { throw invalid }
                if decimal && quotedNumber == nil { quotedNumber = field }
                fields[field] = try number(text, field).string
            case _ where strings.contains(field):
                guard let text = value.string, value.tag == Tag(.str) ||
                        (field == "health-check.expected-status" && value.tag == Tag(.int)) ||
                        (["override.up","override.down"].contains(field) && value.tag == Tag(.int)) else { throw invalid }
                fields[field] = text
            default: continue // Unknown fields stay in the underlying YAML.
            }
        }
    }

    /// Unknown regexp2 matches stay possible. Only definitely excluded nodes
    /// can be omitted from deletion protection.
    struct Filter {
        private let include, exclude: String
        private let excluded: Set<String>
        init(_ fields: [String:String]) {
            include = fields["filter"] ?? ""
            exclude = fields["exclude-filter"] ?? ""
            excluded = Set((fields["exclude-type"] ?? "").lowercased().split(separator: "|").map(String.init))
        }
        func accepts(_ title: String, type: String) -> Bool? {
            if excluded.contains(type.lowercased()) { return false }
            let included = GroupSettings.matches(include, title)
            let removed = exclude.isEmpty ? false : GroupSettings.matches(exclude, title)
            if included == false || removed == true { return false }
            return included == nil || removed == nil ? nil : true
        }
    }

    // The legacy field is applied only when nonempty. The nested option
    // is a pointer, so an explicit empty string clears the original dialer.
    static func dialer(_ fields: [String:String]) -> String? {
        fields["override.dialer-proxy"] ?? fields["dialer-proxy"].flatMap { $0.isEmpty ? nil : $0 }
    }

    static func row(_ index: Int, name: String, node: Node, editing: Bool = false) throws -> SourceRow {
        var fields = ["provider":name]
        var issue: String?, warning: String?
        var quotedNumber: String?
        do {
            try read(node, quotedNumber: &quotedNumber, fields: &fields)
            if editing, let quotedNumber { issue = String(localized: "请将 \(quotedNumber) 填写为整数。", table: "Subscriptions") }
        } catch let error as SourceIssue { issue = error.message }
        if fields["override.dialer-proxy"] == "" { fields["clearDialer"] = "true" }
        let type = fields["type"] ?? ""
        let payload = node["payload"]
        let count = payload?.sequence?.count ?? 0
        if editing, let payload {
            fields["payload"] = try SourceYAML.encoded(payload)
            fields["payloadCount"] = String(count)
        }
        if payload != nil && payload?.sequence == nil { issue = String(localized: "payload 需要节点映射数组。", table: "Subscriptions") }
        let filter = Filter(fields)
        var names = Set<String>(), dialers = Set<String>(), eligible = 0
        let common = dialer(fields)
        let expression = fields["dynamicNode"] != nil
        for (i, item) in (payload?.sequence ?? []).enumerated() {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            let label = String(localized: "payload 第 \(i + 1) 个节点", table: "Subscriptions")
            guard let map = item.mapping, Set(map.keys.compactMap(\.string)).count == map.count,
                  let title = item["name"]?.string, item["name"]?.tag == Tag(.str), GroupSettings.validName(title),
                  let proto = item["type"]?.string, item["type"]?.tag == Tag(.str), !proto.isEmpty else {
                issue = issue ?? String(localized: "\(label) 需要有效的节点映射、名称和类型。", table: "Subscriptions")
                continue
            }
            let included = filter.accepts(title, type: proto)
            guard included != false else { continue }
            guard names.insert(title).inserted else {
                warning = String(localized: "存在同名节点，内核可能跳过重复项。", table: "Subscriptions")
                continue
            }
            eligible += 1
            let dialer = common ?? item["dialer-proxy"]?.string ?? ""
            if !dialer.isEmpty { dialers.insert(dialer) }
            let settings = NodeSettings(proto)
            if settings.known && !expression && included == true {
                // Validate the effective node, without mutating the original payload.
                var effective = item
                if let common { effective["dialer-proxy"] = string(common) }
                for (key, value) in node["override"]?.mapping ?? [:] {
                    guard let key = key.string, !["additional-prefix","additional-suffix","proxy-name","override-expr"].contains(key),
                          strings.contains("override." + key) || flags.contains("override." + key) || numbers.contains("override." + key)
                    else { continue }
                    effective[key] = value
                }
                if !editing, let port = effective["port"], port.tag == Tag(.str),
                   let raw = port.string, !raw.hasPrefix("0"), let number = UInt16(raw) {
                    effective["port"] = Node(String(number))
                }
                do { try NodeYAML.validateKnown(effective, settings: settings, fields: NodeYAML.fields(effective), providerNode: true) }
                catch let error as SourceIssue { issue = issue ?? "\(label) · " + error.message }
            } else if !settings.known { warning = warning ?? String(localized: "含表单未支持的节点协议，已保留原始字段。", table: "Subscriptions") }
        }
        if eligible == 0 && (type == "inline" || count > 0) {
            issue = issue ?? (count == 0 ? String(localized: "内联集合至少需要一个节点。", table: "Subscriptions") : String(localized: "筛选后没有节点，请检查筛选及排除条件。", table: "Subscriptions"))
        }
        var parts = [type == "inline" ? String(localized: "已声明 \(count) 个节点", table: "Subscriptions") : String(localized: "节点数量未知", table: "Subscriptions")]
        if type != "inline", count > 0 { parts.append(String(localized: "备用 \(count) 个", table: "Subscriptions")) }
        if type == "http", let interval = fields["interval"], interval != "0" { parts.append(Settings.intervalLabel(interval)) }
        if fields["health-check.enable"] == "true" { parts.append(String(localized: "已配置检查", table: "Subscriptions")) }
        if fields["filter"] != nil || fields["exclude-filter"] != nil || fields["exclude-type"] != nil { parts.append(String(localized: "有筛选", table: "Subscriptions")) }
        if node["override"] != nil { parts.append(String(localized: "有节点覆写", table: "Subscriptions")) }
        var row = SourceRow(id: index, title: SourcePrivacy.sensitive(name) ? "••••" : name,
                            type: Settings.sources.contains(type) ? type : "未知", detail: parts.joined(separator: " · "),
                            values: fields, yaml: try SourceYAML.encoded(Node([(string(name), node)])))
        row.providerIssue = issue
        row.providerWarning = warning
        row.payloadCount = count
        row.eligiblePayloadCount = eligible
        row.payloadDialers = dialers
        return row
    }

    static func nodes(_ yaml: String, validating: Bool = true) throws -> [SourceRow] {
        guard !yaml.isEmpty else { return [] }
        guard let list = try SourceYAML.parse(yaml).sequence else { throw SourceIssue.invalid(String(localized: "请输入节点 YAML 列表。", table: "Subscriptions")) }
        return try list.enumerated().map { i, node in
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            guard let mapping = node.mapping, Set(mapping.keys.compactMap(\.string)).count == mapping.count,
                  let name = node["name"]?.string, node["name"]?.tag == Tag(.str),
                  GroupSettings.validName(name), node["type"]?.string?.isEmpty == false, node["type"]?.tag == Tag(.str) else {
                throw SourceIssue.invalid(String(localized: "第 \(i + 1) 项需要节点映射、名称和类型。", table: "Subscriptions"))
            }
            var result = try SourceYAML.row(.nodes, i, node)
            let settings = NodeSettings(result.type)
            if validating && settings.known {
                do { try NodeYAML.validateKnown(node, settings: settings, fields: result.values, providerNode: true) }
                catch let error as SourceIssue { throw SourceIssue.invalid(String(localized: "第 \(i + 1) 个节点 · \(error.message)", table: "Subscriptions")) }
            }
            if SourcePrivacy.sensitive(name) || node["name"]?.anchor != nil { result.title = "••••" }
            return result
        }
    }

    static func updating(_ old: Node?, fields: [String:String]) throws -> Node {
        let pair = old?.mapping?.first
        var root = pair?.value.mapping ?? [:]
        if let type = fields["type"], type != root["type"]?.string {
            for key in Settings.http + ["path", "payload"] where fields[key] == nil { root[key] = nil }
        }
        for key in fields.keys.sorted() where key != "provider" {
            guard strings.contains(key) || flags.contains(key) || numbers.contains(key) ||
                    ["header", "payload", "override.proxy-name"].contains(key) else { continue }
            let text = fields[key] ?? ""
            let value: Node?
            if text.isEmpty {
                value = key == "override.dialer-proxy" && fields["clearDialer"] == "true" ? string("") : nil
            } else if flags.contains(key) {
                guard Bool(text) != nil else { throw SourceIssue.invalid(String(localized: "请检查 \(key) 开关。", table: "Subscriptions")) }
                value = Node(text)
            } else if numbers.contains(key) { value = try number(text, key) }
            else if strings.contains(key) { value = string(text) }
            else if key == "header" { value = try ProviderHTTP.headers(text) }
            else if key == "payload" { value = try SourceYAML.parse(text) }
            else if key == "override.proxy-name" {
                if root["override"]?["proxy-name"]?.sequence?.contains(where: { ($0.mapping?.count ?? 0) > 2 }) == true {
                    throw SourceIssue.invalid(String(localized: "名称替换含有扩展字段，请在 YAML 中编辑。", table: "Subscriptions"))
                }
                let rows = Settings.Replacement.decode(text)
                guard !rows.isEmpty else { throw SourceIssue.invalid(String(localized: "请检查名称替换列表。", table: "Subscriptions")) }
                value = Node(rows.map { Node([(Node("pattern"), string($0.pattern)), (Node("target"), string($0.target))]) })
            } else { continue }
            if let dot = key.firstIndex(of: ".") {
                let section = String(key[..<dot])
                if let existing = root[section], existing.mapping == nil {
                    throw SourceIssue.invalid(String(localized: "请先在 YAML 中修复 \(section) 映射。", table: "Subscriptions"))
                }
                var nested = root[section]?.mapping ?? [:]
                nested[String(key[key.index(after: dot)...])] = value
                root[section] = nested.isEmpty ? nil : .mapping(nested)
            } else { root[key] = value }
        }
        if let clear = fields["clearDialer"] {
            if let existing = root["override"], existing.mapping == nil {
                throw SourceIssue.invalid(String(localized: "请先在 YAML 中修复 override 映射。", table: "Subscriptions"))
            }
            var nested = root["override"]?.mapping ?? [:]
            if clear == "true" { nested["dialer-proxy"] = string("") }
            else if fields["override.dialer-proxy"]?.isEmpty != false { nested["dialer-proxy"] = nil }
            root["override"] = nested.isEmpty ? nil : .mapping(nested)
        }
        return Node([(string(fields["provider"] ?? pair?.key.string ?? ""), .mapping(root))])
    }
}
