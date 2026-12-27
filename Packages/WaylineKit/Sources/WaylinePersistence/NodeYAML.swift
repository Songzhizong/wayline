import Foundation
import WaylineDomain
import Yams

/// Patch only fields changed in the form. All other nodes retain their original types and structure.
enum NodeYAML {
    static let flags: Set<String> = ["tls", "skip-cert-verify", "udp", "tfo", "mptcp", "udp-over-tcp",
                                     "reduce-rtt", "disable-sni", "plugin-opts.tls", "plugin-opts.mux",
                                     "plugin-opts.skip-cert-verify"]
    static let numbers: Set<String> = ["port", "alterId", "udp-over-tcp-version", "idle-session-check-interval",
                                       "idle-session-timeout", "min-idle-session"]
    static let lists: Set<String> = ["alpn", "h2-opts.host", "http-opts.path", "host-key"]
    static let headers: Set<String> = ["headers", "ws-opts.headers", "http-opts.headers", "xhttp-opts.headers"]
    static let groups: Set<String> = ["ws-opts", "h2-opts", "http-opts", "xhttp-opts", "grpc-opts",
                                      "reality-opts", "plugin-opts"]

    private static func string(_ value: String) -> Node { Node(value, .implicit, .doubleQuoted) }

    static func fields(_ node: Node) -> [String: String] {
        var result = [String: String]()
        func read(_ key: String, _ value: Node) {
            if flags.contains(key) {
                if value.tag == Tag(.bool), let flag = value.bool { result[key] = String(flag) }
                else { result[key] = "invalid" }
            } else if headers.contains(key), let mapping = value.mapping {
                let pairs = mapping.flatMap { name, entry -> [NodeHeader] in
                    guard let name = name.string else { return [] }
                    let items = entry.sequence?.compactMap(\.string) ?? [entry.string ?? ""]
                    return items.map { NodeHeader(name: name, value: $0) }
                }
                result[key] = NodeHeader.field(pairs)
            } else if lists.contains(key), let items = value.sequence {
                result[key] = items.compactMap(\.string).joined(separator: "\n")
            } else if let scalar = value.string { result[key] = scalar }
        }
        for (key, value) in node.mapping ?? [:] {
            guard let name = key.string else { continue }
            if groups.contains(name) {
                for (subkey, item) in value.mapping ?? [:] {
                    if let field = subkey.string { read(name + "." + field, item) }
                }
            } else if !name.contains(".") { read(name, value) }
        }
        return result
    }

    static func updating(_ old: Node?, fields: [String: String]) throws -> Node {
        var node: Node = old ?? [:]
        if let type = fields["type"], let previous = node["type"]?.string, type != previous {
            node = Node(["name", "server", "port"].compactMap { key in node[key].map { (Node(key), $0) } })
        }
        // Yams Node ignores a nil subscript assignment. Mapping removes the key.
        guard var mapping = node.mapping else { throw SourceIssue.invalid(String(localized: "请填写节点映射。", table: "Subscriptions")) }
        for key in fields.keys.sorted() {
            let value = try encoded(key, fields[key] ?? "")
            let path = key.split(separator: ".", maxSplits: 1).map(String.init)
            if path.count == 2 && groups.contains(path[0]) {
                let current: Node = mapping[path[0]] ?? [:]
                guard var section = current.mapping else { throw SourceIssue.invalid(String(localized: "请先在 YAML 中检查传输配置的结构。", table: "Subscriptions")) }
                section[path[1]] = value
                mapping[path[0]] = section.isEmpty ? nil : .mapping(section)
            } else { mapping[key] = value }
        }
        return .mapping(mapping)
    }

    static func checkHeader(_ name: String, _ value: String) throws {
        guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }),
              !value.contains(where: \.isNewline), value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SourceIssue.invalid(String(localized: "请检查请求头名称和值。", table: "Subscriptions"))
        }
    }

    private static func encoded(_ key: String, _ field: String) throws -> Node? {
        if field.isEmpty { return nil }
        if flags.contains(key) {
            guard let value = Bool(field) else { throw SourceIssue.invalid(String(localized: "请检查开关值。", table: "Subscriptions")) }
            return Node(String(value))
        }
        if numbers.contains(key) {
            guard let n = Int(field), n >= 0, key != "port" || (1...65535).contains(n) else {
                throw SourceIssue.invalid(key == "port" ? String(localized: "端口必须为 1 至 65535。", table: "Subscriptions") : String(localized: "\(key) 需要非负整数。", table: "Subscriptions"))
            }
            return Node(String(n))
        }
        if key == "hop-interval", let seconds = Int(field) {
            guard seconds > 0 else { throw SourceIssue.invalid(String(localized: "端口跳跃间隔必须大于零。", table: "Subscriptions")) }
            return Node(String(seconds))
        }
        if lists.contains(key) {
            let separators = key == "host-key" ? CharacterSet.newlines : CharacterSet(charactersIn: ",\r\n")
            let items = field.components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return items.isEmpty ? nil : Node(items.map(string))
        }
        if headers.contains(key) {
            var pairs = [(Node, Node)]()
            var names = Set<String>()
            let rows = NodeHeader.rows(field)
            guard !rows.isEmpty else { throw SourceIssue.invalid(String(localized: "无法读取请求头。", table: "Subscriptions")) }
            for row in rows {
                let name = row.name.trimmingCharacters(in: .whitespaces)
                try checkHeader(name, row.value)
                if key == "http-opts.headers" {
                    if let i = pairs.firstIndex(where: { $0.0.string == name }) {
                        let items = pairs[i].1.sequence.map { Array($0) } ?? []
                        pairs[i].1 = Node(items + [string(row.value)])
                    } else { pairs.append((string(name), Node([string(row.value)]))) }
                } else {
                    guard names.insert(name.lowercased()).inserted else { throw SourceIssue.invalid(String(localized: "请求头名称重复。", table: "Subscriptions")) }
                    pairs.append((string(name), string(row.value)))
                }
            }
            return Node(pairs)
        }
        return string(field)
    }

    static func validate(_ draft: SourceRow, document: SourceDocument, replacing old: SourceRow?) throws {
        let settings = NodeSettings(draft.type)
        let root = try SourceYAML.parse(draft.yaml)
        if !settings.known {
            // The structured form covers fewer protocols than the bundled adapter parser.
            if ProxyProviderSettings.protocols.contains(draft.type) { return }
            // Preserve an existing unknown protocol, or an exact copy with a new name.
            for source in old.map({ [$0] }) ?? document[.nodes] where source.type == draft.type {
                var original = try SourceYAML.parse(source.yaml)
                original["name"] = root["name"]
                if original == root { return }
            }
            throw SourceIssue.invalid(String(localized: "无法识别节点协议。请检查 type，未知协议只允许原样复制。", table: "Subscriptions"))
        }
        try validateKnown(root, settings: settings, fields: draft.values)
    }

    static func validateKnown(_ root: Node, settings: NodeSettings, fields: [String:String]) throws {
        let strings: Set<String> = ["name", "type", "server", "username", "password", "token", "uuid", "cipher",
            "private-key", "private-key-passphrase",
            "obfs-password", "network", "sni", "servername", "dialer-proxy", "client-fingerprint", "fingerprint",
            "reality-opts.public-key", "reality-opts.short-id", "name-cert-verify", "plugin", "flow", "obfs"]

        func check(_ node: Node, prefix: String = "") throws {
            var seen = Set<String>()
            for (key, value) in node.mapping ?? [:] {
                guard let name = key.string, seen.insert(name).inserted else { throw SourceIssue.invalid(String(localized: "节点字段名称重复或无效。", table: "Subscriptions")) }
                let field = prefix + name
                if strings.contains(field), value.scalar == nil || value.tag != Tag(.str) {
                    throw SourceIssue.invalid(String(localized: "\(field) 应为字符串。纯数字、布尔值或 null 文本请加引号。", table: "Subscriptions"))
                }
                if flags.contains(field), value.tag != Tag(.bool) || value.bool == nil {
                    throw SourceIssue.invalid(String(localized: "\(field) 请使用不带引号的 true 或 false。", table: "Subscriptions"))
                }
                if numbers.contains(field), value.tag != Tag(.int) || (value.int ?? -1) < 0 {
                    throw SourceIssue.invalid(String(localized: "\(field) 请使用非负整数。", table: "Subscriptions"))
                }
                if lists.contains(field), value.sequence?.allSatisfy({ $0.scalar != nil && $0.tag == Tag(.str) }) != true {
                    throw SourceIssue.invalid(String(localized: "\(field) 应为字符串列表。", table: "Subscriptions"))
                }
                if headers.contains(field) {
                    var names = Set<String>()
                    for (key, entry) in value.mapping ?? [:] {
                        guard let name = key.string, key.tag == Tag(.str), names.insert(name.lowercased()).inserted else {
                            throw SourceIssue.invalid(String(localized: "请求头名称重复或无效。", table: "Subscriptions"))
                        }
                        let items: [Node]
                        if field == "http-opts.headers", let list = entry.sequence { items = Array(list) }
                        else if field != "http-opts.headers" { items = [entry] }
                        else { throw SourceIssue.invalid(String(localized: "HTTP 传输的每个请求头值应为列表。", table: "Subscriptions")) }
                        try checkHeader(name, "")
                        for item in items {
                            guard item.tag == Tag(.str), let value = item.string else {
                                throw SourceIssue.invalid(String(localized: "请求头值应为字符串。", table: "Subscriptions"))
                            }
                            try checkHeader(name, value)
                        }
                    }
                }
                if headers.contains(field) || groups.contains(field) {
                    guard value.mapping != nil else { throw SourceIssue.invalid(String(localized: "\(field) 应为 YAML 映射。", table: "Subscriptions")) }
                    if groups.contains(field) { try check(value, prefix: field + ".") }
                }
            }
        }
        try check(root)
        try settings.validate(fields)
    }
}
