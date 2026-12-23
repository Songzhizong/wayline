import Foundation
import WaylineDomain
import Yams

/// One named rule-providers entry. Only changed, understood fields are regenerated.
enum RuleProviderYAML {
    private static func string(_ value: String) -> Node { Node(value, .implicit, .doubleQuoted) }

    static func row(_ index: Int, name: String, node: Node) throws -> SourceRow {
        var fields = ["provider":name]
        var issue: String?
        var count = 0
        if node.mapping == nil { issue = String(localized: "规则集配置需要 YAML 映射。", table: "Subscriptions") }
        for key in RuleProviderSettings.specific + ["type", "behavior"] {
            guard let value = node[key] else { continue }
            switch key {
            case "header":
                do { fields[key] = try ProviderHTTP.read(value) }
                catch { issue = String(localized: "请求头名称应有效，值应为非空字符串数组。", table: "Subscriptions") }
            case "payload":
                guard let items = value.sequence else { issue = String(localized: "payload 需要字符串数组。", table: "Subscriptions"); continue }
                var lines = [String]()
                for (i, item) in items.enumerated() {
                    if i.isMultiple(of: 256) { try Task.checkCancellation() }
                    guard item.tag == Tag(.str), let line = item.string, !line.contains(where: \.isNewline) else {
                        issue = issue ?? String(localized: "第 \(i + 1) 条规则需要单行字符串。", table: "Subscriptions")
                        continue
                    }
                    lines.append(line)
                    if !line.isEmpty { count += 1 }
                }
                fields[key] = lines.joined(separator: "\n")
            case "interval", "size-limit":
                guard value.tag == Tag(.int), let raw = value.string, let number = Int64(raw), number >= 0,
                      key != "interval" || number <= Int64.max / 1_000_000_000 else {
                    issue = String(localized: "\(key) 需要范围内的非负整数。", table: "Subscriptions"); continue
                }
                fields[key] = String(number)
            default:
                guard value.tag == Tag(.str), let text = value.string else {
                    issue = String(localized: "\(key) 需要字符串。", table: "Subscriptions"); continue
                }
                fields[key] = text
            }
        }
        let type = fields["type"] ?? ""
        let behavior = fields["behavior"] ?? ""
        let format = fields["format"] ?? "yaml"
        let knownType = RuleProviderSettings.sources.contains(type)
        let behaviorLabel = RuleProviderSettings.labels[behavior] ?? String(localized: "未知匹配方式", table: "Subscriptions")
        let formatLabel = ["yaml","text","mrs"].contains(format) ? format.uppercased() : String(localized: "未知格式", table: "Subscriptions")
        let detail = behaviorLabel + " · " + (type == "inline" ? String(localized: "\(count) 条") : formatLabel)
        var row = SourceRow(id: index, title: SourcePrivacy.sensitive(name) ? "••••" : name,
                            type: knownType ? type : String(localized: "未知"), detail: detail, values: fields,
                            yaml: try SourceYAML.encoded(Node([(string(name), node)])))
        row.providerIssue = issue
        return row
    }

    static func updating(_ old: Node?, fields: [String:String]) throws -> Node {
        let pair = old?.mapping?.first
        var value = pair?.value.mapping ?? [:]
        let type = fields["type"] ?? value["type"]?.string ?? ""
        if fields["type"] != nil, type != pair?.value["type"]?.string {
            for key in RuleProviderSettings.specific where !RuleProviderSettings.keys(type).contains(key) {
                value[key] = nil
            }
        }
        for key in fields.keys.sorted() where key != "provider" {
            let field = fields[key] ?? ""
            if field.isEmpty { value[key] = nil; continue }
            switch key {
            case "interval", "size-limit":
                guard let n = Int64(field), n >= 0 else { throw SourceIssue.invalid(String(localized: "\(key) 需要非负整数。", table: "Subscriptions")) }
                value[key] = Node(String(n))
            case "payload":
                let lines = RuleProviderSettings.lines(field).filter { !$0.allSatisfy(\.isWhitespace) }
                value[key] = lines.isEmpty ? nil : Node(lines.map { string(String($0)) })
            case "header":
                value[key] = try ProviderHTTP.headers(field)
            default: value[key] = string(field)
            }
        }
        return Node([(string(fields["provider"] ?? pair?.key.string ?? ""), .mapping(value))])
    }
}
