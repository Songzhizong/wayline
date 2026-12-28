import Foundation
import WaylineDomain
import Yams

enum SourceYAML {
    static func parse(_ text: String) throws -> Node {
        guard text.utf8.count <= SubscriptionPayload.byteLimit else { throw Subscription.Failure.tooLarge }
        do {
            guard let root = try Yams.compose(yaml: text) else { throw Subscription.Failure.invalid }
            return root
        } catch let error as YamlError {
            switch error {
            case .scanner(_, _, let mark, _), .parser(_, _, let mark, _), .composer(_, _, let mark, _):
                throw SourceIssue.syntax(mark.line, mark.column)
            default: throw Subscription.Failure.invalid
            }
        }
    }

    static func encoded(_ node: Node) throws -> String {
        // A block scalar at the end of a fragment owns its final line break.
        // Quote just that scalar before trimming the emitter's document newline.
        func safeTail(_ node: Node) -> Node? {
            switch node {
            case .scalar(var scalar) where scalar.string.hasSuffix("\n"):
                scalar.style = .doubleQuoted
                return .scalar(scalar)
            case .mapping(var mapping) where !mapping.isEmpty:
                let i = mapping.endIndex - 1
                guard let value = safeTail(mapping[i].value) else { return nil }
                mapping[i] = (mapping[i].key, value)
                return .mapping(mapping)
            case .sequence(var list) where !list.isEmpty:
                let i = list.endIndex - 1
                guard let value = safeTail(list[i]) else { return nil }
                list[i] = value
                return .sequence(list)
            default: return nil
            }
        }
        var result = try Yams.serialize(node: safeTail(node) ?? node, width: -1, allowUnicode: true)
        if result.hasSuffix("\n") { result.removeLast() }
        return result
    }

    // Yams resolves aliases while parsing. Materialize merge keys before
    // indexing references so preview, overrides and runtime see identical rows.
    // Charge repeated aliases to one document-wide budget before serialization.
    static func expanded(_ root: Node) throws -> Node {
        var remaining = SubscriptionPayload.byteLimit * 2
        func visit(_ node: Node, depth: Int) throws -> Node {
            remaining -= 8
            guard depth <= 64, remaining >= 0 else { throw Subscription.Failure.tooLarge }
            switch node {
            case .alias: throw Subscription.Failure.invalid
            case .scalar(var scalar):
                remaining -= scalar.string.utf8.count
                guard remaining >= 0 else { throw Subscription.Failure.tooLarge }
                scalar.anchor = nil
                return .scalar(scalar)
            case .sequence(var items):
                for i in items.indices { items[i] = try visit(items[i], depth: depth + 1) }
                items.anchor = nil
                return .sequence(items)
            case .mapping(let map):
                var direct = [(Node, Node)](), inherited = [(Node, Node)]()
                var merged = false
                for (key, value) in map {
                    let field = try visit(key, depth: depth + 1)
                    let entry = try visit(value, depth: depth + 1)
                    if key.tag == Tag(.merge) {
                        guard !merged else { throw Subscription.Failure.invalid }
                        merged = true
                        for base in entry.sequence.map(Array.init) ?? [entry] {
                            guard let fields = base.mapping else { throw Subscription.Failure.invalid }
                            var keys = Set<String>()
                            for (k, v) in fields {
                                guard let name = k.string, keys.insert(name).inserted else { throw Subscription.Failure.invalid }
                                inherited.append((k, v))
                            }
                        }
                    } else { direct.append((field, entry)) }
                }
                var seen = Set(direct.compactMap { $0.0.string })
                direct += inherited.filter { seen.insert($0.0.string ?? "").inserted }
                return .mapping(.init(direct, map.tag, map.style, map.mark))
            }
        }
        return try visit(root, depth: 0)
    }

    static func document(_ text: String, id: UUID, version: UUID, parsed: Node? = nil,
                         bindings: ConfigurationLinks = ConfigurationLinks(), indexReferences: Bool = true, retainRules: Bool = false,
                         hiddenNames: Set<String> = [],
                         cachedPool: (Int) -> SourceRow? = { _ in nil },
                         cachedRuleRow: (Int) -> SourceRow? = { _ in nil },
                         cached: (Int) -> ParsedRule? = { _ in nil },
                         onMissing: (SourceUse, String, SourceReferences.Namespace) -> Void = { _, _, _ in }) throws -> SourceDocument {
        let original = try parsed ?? parse(text)
        let root = try text.contains("<<") || (text.contains("&") && text.contains("*")) ? expanded(original) : original
        guard let map = root.mapping, map.filter({ $0.key.string == "proxy-providers" }).count <= 1,
              root["proxy-providers"].map({ $0.mapping != nil }) ?? true else { throw Subscription.Failure.invalid }
        var resources = [ResourceKind: [SourceRow]]()
        for kind in ResourceKind.allCases {
            try Task.checkCancellation()
            let section = root[kind.rawValue]
            if kind.isProvider {
                resources[kind] = try (section?.mapping.map { Array($0) } ?? []).enumerated().map { index, pair in
                    if kind == .proxyProviders, let cached = cachedPool(index) { return cached }
                    let name = pair.0.string ?? ""
                    if index.isMultiple(of: 64) { try Task.checkCancellation() }
                    var item = try row(kind, index, pair.1, provider: name)
                    if kind == .proxyProviders && pair.0.tag != Tag(.str) { item.providerIssue = String(localized: "集合名称需要字符串。", table: "Subscriptions") }
                    return item
                }
            } else {
                resources[kind] = try (section?.sequence.map { Array($0) } ?? []).enumerated().map { index, node in
                    if index.isMultiple(of: 256) { try Task.checkCancellation() }
                    if kind == .rules, let old = cachedRuleRow(index), node.string == old.yaml {
                        // Only reuse immutable presentation data. The current snapshot
                        // supplies its own references, redaction, summary and errors.
                        return SourceRow(id: index, title: old.title, type: old.type, detail: old.detail,
                                         values: old.values, yaml: old.yaml)
                    }
                    return try row(kind, index, node)
                }
            }
        }
        // Yams resolves aliases to the original scalar's mark. A scalar anchored in a
        // password or header must not become visible through a resource name.
        var hidden = hiddenNames
        if text.contains("&") && text.contains("*") {
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            func inspect(_ node: Node?) {
                guard let mark = node?.mark, lines.indices.contains(mark.line - 1),
                      let value = node?.string else { return }
                let line = lines[mark.line - 1].unicodeScalars
                if line.dropFirst(mark.column - 1).first == "&" { hidden.insert(value) }
            }
            for kind in [ResourceKind.nodes, .groups] {
                for node in root[kind.rawValue]?.sequence ?? [] { inspect(node["name"]) }
            }
            for pair in root["proxy-providers"]?.mapping ?? [:] {
                inspect(pair.key)
                for item in pair.value["payload"]?.sequence ?? [] { inspect(item["name"]) }
            }
            for pair in root["rule-providers"]?.mapping ?? [:] { inspect(pair.key) }
            for pair in root["sub-rules"]?.mapping ?? [:] { inspect(pair.key) }
            for rule in root["rules"]?.sequence ?? [] { inspect(rule) }
        }
        for kind in [ResourceKind.nodes, .groups, .ruleProviders, .proxyProviders] {
            for row in resources[kind] ?? [] where row.title == "••••" { hidden.insert(row.key(kind)) }
        }
        if !hidden.isEmpty {
            for kind in ResourceKind.allCases {
                for row in resources[kind] ?? [] where hidden.contains(row.key(kind)) {
                    resources[kind]?[row.id].title = "••••"
                }
            }
        }
        // A structural preview uses an allowlist. Never echo comments, nested credentials or unknown values.
        let preview = map.map { key, _ -> String in
            guard let name = key.string, ResourceKind(rawValue: name) != nil ||
                    ["dns", "tun", "proxy-providers", "sub-rules", "mode", "mixed-port", "sniffer"].contains(name)
            else { return "••••: ••••" }
            guard let kind = ResourceKind(rawValue: name), let rows = resources[kind], !rows.isEmpty else {
                return name + ": ••••"
            }
            return name + ":\n" + rows.map { row in
                switch kind {
                case .rules: "  - \(row.type),••••"
                case .ruleProviders, .proxyProviders: "  ••••: {type: \(row.displayType(kind)), …}"
                default: "  - {name: ••••, type: \(row.displayType(kind)), …}"
                }
            }.joined(separator: "\n")
        }.joined(separator: "\n")
        var document = SourceDocument(id: id, version: version, text: text, preview: preview, resources: resources,
                              hasDNS: root["dns"] != nil, hasTUN: root["tun"] != nil)
        if let dns = root["dns"], dns["enable"]?.bool == true {
            let policy = dns["proxy-server-nameserver-policy"] ?? dns["nameserver-policy"]
            for (key, value) in policy?.mapping ?? [:] {
                guard let pattern = key.string?.lowercased(), !pattern.contains(":") else { continue }
                let entries = value.sequence.map { Array($0) } ?? [value]
                let servers = entries.compactMap { $0.string }
                guard servers.count == entries.count, servers.allSatisfy({
                    !$0.isEmpty && $0.rangeOfCharacter(from: CharacterSet(charactersIn: "#@?").union(.whitespacesAndNewlines)) == nil
                }) else { continue }
                document.nodeDNSPolicies[pattern] = servers
            }
            document.notices.append(policy == nil
                ? String(localized: "来源启用了 DNS。本地代理不继承该设置，IP 与地理规则的匹配结果可能不同。", table: "Subscriptions")
                : String(localized: "来源启用了 DNS 分域策略。仅匹配的订阅节点可使用该策略，其他查询仍使用本地 DNS 设置。", table: "Subscriptions"))
        }
        if let hosts = root["hosts"]?.mapping, !hosts.isEmpty {
            document.notices.append(String(localized: "来源包含 \(hosts.count) 条 Hosts 映射。本地代理不继承这些映射，节点解析与目标地址可能不同。", table: "Subscriptions"))
        }
        document.links = bindings
        document.hiddenNames = hidden
        document.subRuleNames = root["sub-rules"]?.mapping?.keys.compactMap(\.string) ?? []
        if indexReferences {
            var check = RuleDiagnostics(document)
            let references = SourceReferences(root).index(cached: cached, inspect: { rule, i, sub in
                if retainRules && i != nil { document.parsedRules.append(rule) }
                if let sub { document.subRules[sub, default: []].append(rule) }
                check.record(rule, index: i, sub: sub, in: &document)
            }, onMissing: { use, name, provider in
                if use.owner == .nodes || use.owner == nil && !use.ruleReference && provider == .outbound {
                    let owner = use.index.map { document[.nodes][$0].key(.nodes) } ?? use.location
                    document.errors.insert(.reference(owner, name))
                    if document.notices.count < 5 { document.notices.append(String(localized: "\(use.location) 的引用目标不存在。", table: "Subscriptions")) }
                }
                if provider == .ruleProvider, use.requirement != nil {
                    document.errors.insert(.reference(use.location, name))
                    document.missingProviderUses[name, default: []].append(use)
                }
                if provider == .ruleProvider, use.requirement != nil, document.providerErrors.isEmpty {
                    document.providerErrors.append(String(localized: "\(use.location) 引用了不存在的规则集。", table: "Subscriptions"))
                }
                onMissing(use, name, provider)
            })
            document.references = references
            check.finish(&document, root: root)
        }
        if retainRules && !indexReferences {
            document.parsedRules = document[.rules].map { ParsedRule($0.yaml) }
        }
        return document
    }

    static func row(_ kind: ResourceKind, _ index: Int, _ node: Node, provider: String? = nil) throws -> SourceRow {
        if kind == .rules {
            let rule = node.string ?? ""
            let key = rule.prefix { $0 != "," }.trimmingCharacters(in: .whitespaces).uppercased()
            let type = RuleSettings.labels[RuleSettings.base(key)] != nil || ["UID", "FINAL"].contains(key) ? key : "未知"
            var row = SourceRow(id: index, title: ParsedRule.isSensitive(rule) ? "••••" : rule, type: type,
                                detail: "", values: ["rule": rule], yaml: rule)
            row.offset = index
            return row
        }
        if kind == .proxyProviders, let provider { return try ProxyProviderYAML.row(index, name: provider, node: node) }
        if let provider { return try RuleProviderYAML.row(index, name: provider, node: node) }
        var values = kind == .nodes ? NodeYAML.fields(node) : [:]
        for (key, value) in node.mapping ?? [:] where kind != .nodes {
            if let key = key.string {
                if kind == .groups, GroupYAML.flags.contains(key) {
                    values[key] = value.tag == Tag(.bool) ? value.bool.map(String.init) : "invalid"
                } else if let scalar = value.string { values[key] = scalar }
                else if key == "proxies" || key == "use" {
                    values[key] = value.sequence?.compactMap(\.string).joined(separator: "\n")
                }
            }
        }
        let detail: String
        switch kind {
        case .nodes:
            let settings = NodeSettings(values["type"] ?? "")
            var labels = [String]()
            if let raw = values["port"], let port = UInt16(raw), port > 0 { labels.append(String(localized: "端口 \(Int(port))", table: "Subscriptions")) }
            if settings.secure(values) { labels.append("TLS") }
            if settings.hasUDPOption && values["udp"] == "true" { labels.append("UDP") }
            detail = labels.joined(separator: " · ")
        case .groups:
            detail = GroupSettings.summary(values)
        case .ruleProviders, .proxyProviders: throw SourceIssue.invalid(String(localized: "请输入集合名称。", table: "Subscriptions"))
        case .rules: detail = ""
        }
        let title = values["name"] ?? "—"
        var row = SourceRow(id: index, title: SourcePrivacy.sensitive(title) ? "••••" : title, type: values["type"] ?? "—",
                         detail: detail, values: values, yaml: try encoded(node))
        if kind == .groups { row.groupIssue = GroupYAML.formatIssue(node) }
        return row
    }

    static func applying(_ change: SourceChange, to text: String) throws -> String {
        let root = try parse(text)
        let draft: String
        if case .raw(let raw) = change { draft = raw }
        else { draft = try modifying(change, root: root, text: text) }
        switch change {
        case .moveRule, .delete(.rules, _), .fields(.rules, _, _), .fragment(.rules, _, _):
            return draft
        default:
            return try SourceReferences(root).reconcile(change, draft: draft)
        }
    }

    private static func modifying(_ change: SourceChange, root: Node, text: String) throws -> String {
        guard let mapping = root.mapping, mapping.style != .flow else {
            throw SourceIssue.invalid(String(localized: "行内根映射请使用原始配置编辑。", table: "Subscriptions"))
        }
        let kind: ResourceKind
        switch change {
        case .fields(let k, _, _), .fragment(let k, _, _), .delete(let k, _): kind = k
        case .moveRule: kind = .rules
        default: throw SourceIssue.stale
        }
        let section = root[kind.rawValue]
        let providers = kind.isProvider
        var entries = providers ? (section?.mapping?.map { Node([($0, $1)]) } ?? []) : (section?.sequence?.map { $0 } ?? [])
        let original = entries
        var order = entries.indices.map { Optional($0) }
        var changed: Int?
        switch change {
        case .delete(_, let indices):
            guard indices.isSubset(of: Set(entries.indices)) else { throw SourceIssue.stale }
            for i in indices.sorted(by: >) { entries.remove(at: i); order.remove(at: i) }
        case .moveRule(let from, let to):
            guard entries.indices.contains(from), entries.indices.contains(to) else { throw SourceIssue.stale }
            entries.insert(entries.remove(at: from), at: to)
            order.insert(order.remove(at: from), at: to)
        case .fields(_, let index, _), .fragment(_, let index, _):
            if let index, !entries.indices.contains(index) { throw SourceIssue.stale }
            let node: Node
            if case .fields(_, _, let fields) = change {
                node = try updating(index.map { entries[$0] }, kind: kind, fields: fields)
            } else if case .fragment(_, _, let yaml) = change {
                node = kind == .rules ? Node(yaml, .implicit, .doubleQuoted) : try parse(yaml)
            } else { throw SourceIssue.stale }
            if providers {
                guard node.mapping?.count == 1, let pair = node.mapping?.first,
                      pair.key.string?.isEmpty == false, pair.value.mapping != nil else {
                    throw SourceIssue.invalid(String(localized: "请填写单个集合的名称与配置。", table: "Subscriptions"))
                }
            }
            if kind != .rules {
                func name(_ entry: Node) -> String? { providers ? entry.mapping?.first?.key.string : entry["name"]?.string }
                guard let title = name(node), !title.isEmpty,
                      !entries.indices.contains(where: { $0 != index && name(entries[$0]) == title }) else {
                    throw SourceIssue.invalid(String(localized: "名称不能为空或与现有资源重复。", table: "Subscriptions"))
                }
            } else if node.string?.contains(",") != true {
                throw SourceIssue.invalid(String(localized: "规则需包含匹配类型与目标策略，以逗号分隔。", table: "Subscriptions"))
            }
            if let index { entries[index] = node; changed = index }
            else { changed = entries.count; entries.append(node); order.append(nil) }
        default: throw SourceIssue.stale
        }

        let key = kind.rawValue
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.components(separatedBy: newline)
        let desired = providers ? Node(entries.compactMap { entry -> (Node, Node)? in entry.mapping?.first }) : Node(entries)
        func matches(_ check: Node) -> Bool {
            check[key] == desired && mapping.allSatisfy { $0.key.string == key || check[$0.key] == $0.value }
        }
        // Scalar form edits normally require replacing only a token. Verify the parsed result
        // before accepting that shortcut, including when an anchor is referenced elsewhere.
        if case .fields(_, let index?, let fields) = change,
           let patched = patchScalars(lines, newline: newline, kind: kind, keys: Array(fields.keys),
                                      before: original[index], after: entries[index]),
           let check = try? parse(patched), matches(check) {
            return patched
        }
        let keys = Array(mapping.keys)
        let position = keys.firstIndex { $0.string == key }
        let end = lines.firstIndex(where: { $0 == "..." }) ?? lines.count
        let start = position.flatMap { keys[$0].mark?.line }.map { $0 - 1 } ?? end
        let stop = position.flatMap { $0 + 1 < keys.count ? keys[$0 + 1].mark?.line : nil }.map { $0 - 1 } ?? end
        guard start >= 0, stop >= start, stop <= lines.count else { throw SourceIssue.stale }
        let marks = original.compactMap { (providers ? $0.mapping?.first?.key.mark : $0.mark)?.line }.map { $0 - 1 }
        var replacement: [String]
        if !entries.isEmpty, let first = marks.first, first > start, marks.count == original.count,
           marks.last! < stop, zip(marks, marks.dropFirst()).allSatisfy({ $0 < $1 }),
           section?.sequence?.style != .flow, section?.mapping?.style != .flow {
            // Keep untouched entries byte-for-byte, even with custom protocol fields and comments.
            replacement = Array(lines[start..<first])
            let indent = String(lines[first].prefix { $0 == " " })
            for (i, old) in order.enumerated() {
                if let old, i != changed {
                    replacement += lines[marks[old]..<(old + 1 < marks.count ? marks[old + 1] : stop)]
                } else {
                    let snippet = try encoded(entries[i]).components(separatedBy: "\n")
                    replacement += snippet.enumerated().map { n, line in
                        indent + (providers ? "" : n == 0 ? "- " : "  ") + line
                    }
                }
            }
        } else {
            replacement = try encoded(Node([(Node(key), desired)])).components(separatedBy: "\n")
        }
        lines.replaceSubrange(start..<stop, with: replacement)
        let result = lines.joined(separator: newline)
        let check = try parse(result)
        guard matches(check) else {
            throw SourceIssue.invalid(String(localized: "无法安全保留其他字段，请使用原始配置编辑。", table: "Subscriptions"))
        }
        return result
    }

    private static func patchScalars(_ input: [String], newline: String, kind: ResourceKind,
                                     keys: [String], before: Node, after: Node) -> String? {
        func field(_ entry: Node, key: String) -> Node? {
            if kind == .rules { return entry }
            if !kind.isProvider { return entry[key] }
            let pair = entry.mapping?.first
            return key == "provider" ? pair?.key : pair?.value[key]
        }
        var edits = [(Int, Int, String, String)]()
        for key in keys {
            guard let node = field(before, key: key), let mark = node.mark, let old = node.string,
                  !old.isEmpty, !old.contains(where: \.isNewline),
                  let new = field(after, key: key), new.string != nil,
                  let literal = try? encoded(new), !literal.contains(where: \.isNewline) else { return nil }
            edits.append((mark.line - 1, mark.column - 1, old, literal))
        }
        var output = input
        for (line, column, old, literal) in edits.sorted(by: { $0.1 > $1.1 }) {
            guard output.indices.contains(line), column >= 0 else { return nil }
            let scalars = output[line].unicodeScalars
            guard let start = scalars.index(scalars.startIndex, offsetBy: column, limitedBy: scalars.endIndex),
                  start < scalars.endIndex else { return nil }
            let quote = scalars[start] == "'" || scalars[start] == "\"" ? String(scalars[start]) : ""
            let token = quote + old + quote
            guard scalars[start...].starts(with: token.unicodeScalars) else { return nil }
            let end = scalars.index(start, offsetBy: token.unicodeScalars.count)
            output[line].replaceSubrange(start..<end, with: literal)
        }
        return output.joined(separator: newline)
    }

    // Switch editor modes without touching the stored source or dropping protocol-specific fields.
    static func draft(_ kind: ResourceKind, yaml: String, fields: [String: String]) throws -> SourceRow {
        if kind == .rules { return try row(kind, 0, Node(fields["rule"] ?? yaml)) }
        let existing = yaml.isEmpty ? nil : try parse(yaml)
        if let existing {
            guard existing.mapping != nil else { throw SourceIssue.invalid(String(localized: "请填写单个资源的 YAML 映射。", table: "Subscriptions")) }
            if kind.isProvider, existing.mapping?.count != 1 || existing.mapping?.first?.value.mapping == nil || existing.mapping?.first?.key.tag != Tag(.str) {
                throw SourceIssue.invalid(String(localized: "请填写单个集合的名称与配置。", table: "Subscriptions"))
            }
        }
        let value = try updating(existing, kind: kind, fields: fields)
        if kind.isProvider, let pair = value.mapping?.first {
            if kind == .proxyProviders {
                // Resolve implicit tags of newly constructed Yams scalars just as on disk.
                let definition = fields.isEmpty ? pair.value : try parse(encoded(pair.value))
                return try ProxyProviderYAML.row(0, name: pair.key.string ?? "", node: definition, editing: true)
            }
            return try row(kind, 0, pair.value, provider: pair.key.string)
        }
        return try row(kind, 0, value)
    }

    private static func updating(_ old: Node?, kind: ResourceKind, fields: [String: String]) throws -> Node {
        if kind == .rules { return Node(fields["rule"] ?? "", .implicit, .doubleQuoted) }
        if kind == .groups { return try GroupYAML.updating(old, fields: fields) }
        if kind == .nodes { return try NodeYAML.updating(old, fields: fields) }
        if kind == .proxyProviders { return try ProxyProviderYAML.updating(old, fields: fields) }
        return try RuleProviderYAML.updating(old, fields: fields)
    }
}
