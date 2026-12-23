import Foundation
import WaylineDomain
import Yams

enum ProviderHTTP {
    static func validURL(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url, encodingInvalidCharacters: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host?.isEmpty == false, !url.contains(where: \.isWhitespace),
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return false }
        return true
    }

    static func read(_ node: Node) throws -> String {
        let invalid = SourceIssue.invalid(String(localized: "请求头名称应有效且不重复，值应为非空字符串数组。", table: "Subscriptions"))
        guard let mapping = node.mapping else { throw invalid }
        var rows = [NodeHeader](), seen = Set<String>()
        for (field, values) in mapping {
            guard let key = field.string, field.tag == Tag(.str), seen.insert(key.lowercased()).inserted,
                  let items = values.sequence, !items.isEmpty else { throw invalid }
            for item in items {
                guard let text = item.string, item.tag == Tag(.str) else { throw invalid }
                try NodeYAML.checkHeader(key, text)
                rows.append(NodeHeader(name: key, value: text))
            }
        }
        return NodeHeader.field(rows)
    }

    static func headers(_ field: String) throws -> Node {
        func string(_ value: String) -> Node { Node(value, .implicit, .doubleQuoted) }
        var names = [String:String](), headers = [String:[Node]]()
        let rows = NodeHeader.rows(field)
        guard !rows.isEmpty else { throw SourceIssue.invalid(String(localized: "无法读取请求头。", table: "Subscriptions")) }
        for row in rows {
            try NodeYAML.checkHeader(row.name, row.value)
            let key = row.name.lowercased()
            if names[key] == nil { names[key] = row.name }
            headers[key, default: []].append(string(row.value))
        }
        return Node(headers.keys.sorted().map { (string(names[$0] ?? $0), Node(headers[$0] ?? [])) })
    }
}
