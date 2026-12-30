import Foundation
import WaylineDomain
import Yams

/// References resolve in a typed namespace, even when all three names are identical.
struct SourceReferences {
    enum Namespace {
        case outbound, proxyProvider, ruleProvider
        var kinds: [ResourceKind] {
            switch self {
            case .outbound: [.nodes, .groups]
            case .proxyProvider: [.proxyProviders]
            case .ruleProvider: [.ruleProviders]
            }
        }
    }

    private struct Key: Hashable {
        let provider: Namespace
        let name: String

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.provider == rhs.provider && lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(provider)
            hasher.combine(name.sourceKey)
        }
    }

    private struct Definition {
        let kind: ResourceKind
        let index: Int
        let key: Key
        let value: Node
    }

    private struct Token {
        let key: Key
        let range: Range<String.Index>
    }

    private struct Reference {
        let node: Node
        let tokens: [Token]
        let use: SourceUse
        let format: Format
        let allowFinal: Bool
    }

    private let root: Node
    private let definitions: [Definition]

    init(_ root: Node) {
        self.root = root
        var items: [Definition] = []
        for kind in [ResourceKind.nodes, .groups] {
            for (index, node) in (root[kind.rawValue]?.sequence ?? []).enumerated() {
                if let name = node["name"]?.string {
                    items.append(Definition(kind: kind, index: index, key: Key(provider: .outbound, name: name), value: node))
                }
            }
        }
        for (index, pair) in (root["rule-providers"]?.mapping ?? [:]).enumerated() {
            if let name = pair.key.string {
                items.append(Definition(kind: .ruleProviders, index: index, key: Key(provider: .ruleProvider, name: name), value: pair.value))
            }
        }
        for (index, pair) in (root["proxy-providers"]?.mapping ?? [:]).enumerated() {
            if let name = pair.key.string {
                items.append(Definition(kind: .proxyProviders, index: index,
                                        key: Key(provider: .proxyProvider, name: name), value: pair.value))
            }
        }
        definitions = items
    }

    static let reserved = GroupSettings.builtins + ["GLOBAL"]

    // Walk dependencies iteratively so long upstream chains cannot overflow the stack.
    static func cycles(in doc: SourceDocument, possible: Bool = false) -> Set<[String]> {
        let edges = doc.dependencyGraph(possible: possible)
        var done = Set<String>(), result = Set<[String]>()
        for start in edges.keys.sorted() where !done.contains(start) {
            var active = [String: Int]()
            var path = [String]()
            var stack = [(start, false)]
            while let (name, leaving) = stack.popLast() {
                if leaving {
                    done.insert(name)
                    active[name] = nil
                    path.removeLast()
                } else if let i = active[name] {
                    // Anchor each cycle independently of the traversal's entry point.
                    if let pivot = path[i...].indices.min(by: { path[$0] < path[$1] }) {
                        result.insert(Array(path[pivot...] + path[i..<pivot]))
                    }
                } else if !done.contains(name), let next = edges[name] {
                    active[name] = path.count
                    path.append(name)
                    stack.append((name, true))
                    for child in next.reversed() { stack.append((child, false)) }
                }
            }
        }
        return result
    }

    static func checkDependencies(_ kind: ResourceKind, draft: SourceRow, old: SourceRow?, doc: SourceDocument) throws {
        guard kind == .nodes || kind == .groups else { return }
        let links = doc.dependencyGraph(replacing: kind, old: old, draft: draft)
        let targets = links[draft.key(kind)] ?? []
        let names = Set([draft.key(kind), old?.key(kind)].compactMap { $0 })
        var pending = targets, visited = Set<String>()
        while let name = pending.popLast() {
            guard !names.contains(name) else { throw SourceIssue.invalid(String(localized: "策略组成员或拨号代理形成循环引用。", table: "Subscriptions")) }
            if visited.insert(name).inserted { pending += links[name] ?? [] }
        }
        if kind == .nodes, let target = targets.first, links[target] == nil && !doc[.nodes].contains(where: { $0.key(.nodes) == target }) && !reserved.contains(target) {
            throw SourceIssue.invalid(String(localized: "拨号代理不存在，请选择当前来源的节点或策略组。", table: "Subscriptions"))
        }
    }

    static func indexSuspended(in doc: inout SourceDocument) throws {
        var lookup = [Key:(ResourceKind,Int)]()
        var root: Node = [:]
        for kind in [ResourceKind.nodes, .groups] {
            for row in doc[kind] {
                lookup[Key(provider: .outbound, name: row.key(kind))] = (kind, row.id)
            }
        }
        for kind in [ResourceKind.nodes, .groups] {
            let rows = doc.conflicts[kind] ?? []
            for row in rows { lookup[Key(provider: .outbound, name: row.key(kind))] = (kind, row.id) }
            root[kind.rawValue] = Node(try rows.map { try SourceYAML.parse($0.yaml) })
        }
        let pools = doc.conflicts[.proxyProviders] ?? []
        for row in doc[.proxyProviders] + pools {
            lookup[Key(provider: .proxyProvider, name: row.key(.proxyProviders))] = (.proxyProviders, row.id)
        }
        root["proxy-providers"] = Node(try pools.compactMap { entry -> (Node, Node)? in try SourceYAML.parse(entry.yaml).mapping?.first })
        if let providers = doc.conflicts[.ruleProviders] {
            root["rule-providers"] = Node(try providers.compactMap { entry -> (Node, Node)? in try SourceYAML.parse(entry.yaml).mapping?.first })
        }
        let nodes = Set(lookup.compactMap { $0.value.0 == .nodes ? $0.key.name : nil })
        SourceReferences(root).scan(knownNodes: nodes) { ref in
            guard let kind = ref.use.owner, let i = ref.use.index, let owner = doc.conflicts[kind]?[i] else { return }
            var use = SourceUse(owner: kind, index: owner.id, location: String(localized: "名称冲突中的\(ref.use.location)", table: "Subscriptions"))
            use.inactive = ref.use.inactive
            for token in ref.tokens {
                if let (target, index) = lookup[token.key] {
                    doc.references[target, default: [:]][index, default: []].append(use)
                } else if !use.inactive && (token.key.provider != .outbound || !reserved.contains(token.key.name)) {
                    // A raw edit must not silently break a suspended addition.
                    doc.errors.insert(.suspendedReference(kind, owner.offset, token.key.name))
                }
            }
        }
    }

    func index(cached: (Int) -> ParsedRule?, inspect: (ParsedRule, Int?, String?) -> Void, onMissing: (SourceUse, String, Namespace) -> Void) -> [ResourceKind: [Int: [SourceUse]]] {
        let lookup = Dictionary(grouping: definitions, by: \.key)
        var result = [ResourceKind: [Int: [SourceUse]]]()
        scan(cached: cached, inspect: inspect) { ref in
            for token in ref.tokens {
                guard let targets = lookup[token.key] else {
                    if ref.use.inactive { continue }
                    if token.key.provider != .outbound || !Self.reserved.contains(token.key.name) {
                        onMissing(ref.use, token.key.name, token.key.provider)
                    }
                    continue
                }
                for target in targets {
                    result[target.kind, default: [:]][target.index, default: []].append(ref.use)
                }
            }
        }
        return result
    }

    func reconcile(_ change: SourceChange, draft: String) throws -> String {
        let updated = SourceReferences(try SourceYAML.parse(draft))
        let previous = Dictionary(grouping: definitions, by: \.key)
        let current = Dictionary(grouping: updated.definitions, by: \.key)
        let reserved = Self.reserved
        for (key, items) in current where items.count > (previous[key]?.count ?? 0) {
            if key.provider == .proxyProvider && key.name == "default" {
                throw SourceIssue.invalid(String(localized: "default 是内核保留的集合名称。", table: "Subscriptions"))
            }
            if items.count > 1 || (key.provider == .outbound && reserved.contains(key.name)) {
                throw SourceIssue.invalid(String(localized: "名称已被占用。节点和策略组不能重名，也不能使用内置出口名称。", table: "Subscriptions"))
            }
            guard !key.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SourceIssue.invalid(String(localized: "资源名称不能为空。", table: "Subscriptions"))
            }
        }
        let removed = Set(previous.keys).subtracting(current.keys)
        guard !removed.isEmpty else { return draft }
        var renames = [Key: String]()
        let originalByKind = Dictionary(grouping: definitions, by: \.kind)
        let updatedByKind = Dictionary(grouping: updated.definitions, by: \.kind)
        for old in definitions where removed.contains(old.key) {
            guard let candidates = updatedByKind[old.kind], candidates.indices.contains(old.index),
                  candidates[old.index].index == old.index else { continue }
            let new = candidates[old.index]
            guard previous[new.key] == nil, previous[old.key]?.count == 1 else { continue }
            switch change {
            case .fields(let kind, let index, _), .fragment(let kind, let index, _):
                guard kind == old.kind, index == old.index else { continue }
            case .raw:
                // Only infer a raw rename when the entry stayed put and its other fields are identical.
                var value = old.value
                if old.key.provider == .outbound { value["name"] = new.value["name"] }
                guard value == new.value,
                      originalByKind[old.kind]?.count == candidates.count
                else { continue }
            default: continue
            }
            renames[old.key] = new.key.name
        }
        var edits = [(Node, String)]()
        var blocked = [String]()
        updated.scan(knownNodes: Set(definitions.filter { $0.kind == .nodes }.map { $0.key.name })) { reference in
            guard var value = reference.node.string else { return }
            var changed = false
            for token in reference.tokens.sorted(by: { $0.range.lowerBound > $1.range.lowerBound })
                where removed.contains(token.key) {
                if reference.use.inactive && renames[token.key] == nil { continue }
                guard let name = renames[token.key], token.key.provider == .proxyProvider || !name.contains(where: { ",\r\n".contains($0) }),
                      name == name.trimmingCharacters(in: .whitespaces) else {
                    blocked.append(reference.use.location)
                    continue
                }
                value.replaceSubrange(token.range, with: name)
                changed = true
            }
            if changed, reference.format == .rule {
                // A provider name containing parentheses can change logical nesting.
                // Recheck both syntax and the ordered sequence of referenced fields.
                let after = ParsedRule(value, scope: reference.allowFinal ? .source : .routing)
                let expected = reference.tokens.map { renames[$0.key] ?? $0.key.name }
                let actual = after.providers + (after.type == "SUB-RULE" ? [] : [after.target])
                guard after.issue == nil, actual == expected else {
                    blocked.append(reference.use.location)
                    return
                }
            }
            if changed, reference.format != .rule {
                let expected = reference.tokens.map { Key(provider: $0.key.provider, name: renames[$0.key] ?? $0.key.name) }
                guard Self.tokens(value, reference.format).map(\.key) == expected else {
                    blocked.append(reference.use.location)
                    return
                }
            }
            if changed { edits.append((reference.node, value)) }
        }
        if let first = blocked.first {
            throw SourceIssue.invalid(String(localized: "仍有 \(blocked.count) 处引用，首处位于\(first)。请先修改引用，再保存。", table: "Subscriptions"))
        }
        guard !edits.isEmpty else { return draft }
        let (patched, parsed) = try ReferencePatch.apply(edits, to: draft, original: updated.root)
        let check = SourceReferences(parsed)
        var unresolved = false
        check.scan { ref in
            if !ref.use.inactive && ref.tokens.contains(where: { removed.contains($0.key) }) { unresolved = true }
        }
        guard !unresolved else { throw ReferencePatch.unsafe }
        return patched
    }

    private enum Format {
        case target, provider, proxyProvider, rule, tunnel, dnsServer, dnsFilter, fakeRule
    }

    private func scan(knownNodes: Set<String> = [],
                      cached: (Int) -> ParsedRule? = { _ in nil },
                      inspect: (ParsedRule, Int?, String?) -> Void = { _, _, _ in },
                      _ visit: (Reference) -> Void) {
        var seenFallback = false
        var nodeNames = knownNodes
        for definition in definitions where definition.kind == .nodes { nodeNames.insert(definition.key.name) }
        func add(_ node: Node?, _ format: Format, _ label: String, _ kind: ResourceKind? = nil, _ i: Int? = nil, sub: String? = nil, requires: SourceUse.Requirement? = nil, download: Bool = false, inactive: Bool = false) {
            guard let node else { return }
            let tokens: [Token]
            let allowFinal = kind == .rules && !seenFallback
            if format == .rule {
                // The first terminal can change when the source is merged.
                let rule: ParsedRule
                if let previous = i.flatMap(cached), previous.type != "FINAL" {
                    rule = previous
                } else {
                    rule = ParsedRule(node.string ?? "", scope: allowFinal ? .source : .routing)
                }
                if kind == .rules && (rule.type == "MATCH" || rule.type == "FINAL") { seenFallback = true }
                inspect(rule, i, sub)
                var ranges = rule.providerRanges.map { Token(key: Key(provider: .ruleProvider, name: String(rule.raw[$0])), range: $0) }
                if rule.type != "SUB-RULE", let range = rule.targetRange, !rule.target.isEmpty {
                    ranges.append(Token(key: Key(provider: .outbound, name: rule.target), range: range))
                }
                tokens = ranges
            } else {
                guard let value = node.string, !value.isEmpty else { return }
                tokens = Self.tokens(value, format)
            }
            guard !tokens.isEmpty else { return }
            var use: SourceUse
            if kind == .rules, let i {
                use = SourceUse(rule: i, line: node.mark?.line)
            } else {
                let location = node.mark.map { String(localized: "\(label) · 第 \($0.line) 行", table: "Subscriptions") } ?? label
                use = SourceUse(owner: kind, index: i, location: location)
            }
            use.providerDownload = download
            use.inactive = inactive
            use.requirement = requires
            use.ruleReference = format == .rule
            visit(Reference(node: node, tokens: tokens, use: use, format: format, allowFinal: allowFinal))
        }
        for d in definitions {
            let i = d.index
            switch d.kind {
            case .groups:
                let title = "#\(i + 1)"
                let all = d.value["include-all"]?.bool == true || d.value["include-all-providers"]?.bool == true
                for pool in d.value["use"]?.sequence ?? [] {
                    add(pool, .proxyProvider, String(localized: "策略组\(title) 的代理集合", table: "Subscriptions"), .groups, i, inactive: all)
                }
                add(d.value["empty-fallback"], .target, String(localized: "策略组\(title) 的空组回退出口", table: "Subscriptions"), .groups, i)
                if d.value["type"]?.string == "select", let selected = d.value["default-selected"]?.string,
                   d.value["proxies"]?.sequence?.contains(where: { $0.string == selected }) == true ||
                   (d.value["include-all"]?.bool == true || d.value["include-all-proxies"]?.bool == true)
                    && nodeNames.contains(selected) {
                    add(d.value["default-selected"], .target, String(localized: "策略组\(title) 的默认成员", table: "Subscriptions"), .groups, i)
                }
                for member in d.value["proxies"]?.sequence ?? [] {
                    add(member, .target, String(localized: "策略组\(title) 的成员", table: "Subscriptions"), .groups, i)
                }
            case .nodes:
                add(d.value["dialer-proxy"], .target, String(localized: "节点 #\(i + 1) 的拨号代理", table: "Subscriptions"), .nodes, i)
            case .proxyProviders:
                let label = String(localized: "代理集合 #\(i + 1)", table: "Subscriptions")
                if d.value["type"]?.string == "http" {
                    add(d.value["proxy"], .target, String(localized: "\(label) 的下载代理", table: "Subscriptions"), d.kind, i, download: true)
                }
                let overridden = d.value["override"]?["dialer-proxy"] != nil
                let common = overridden || d.value["dialer-proxy"]?.string?.isEmpty == false
                add(d.value["dialer-proxy"], .target, String(localized: "\(label) 的集合拨号代理", table: "Subscriptions"), d.kind, i, inactive: overridden)
                add(d.value["override"]?["dialer-proxy"], .target, String(localized: "\(label) 的节点参数覆写", table: "Subscriptions"), d.kind, i)
                let filter = ProxyProviderYAML.Filter(["filter":d.value["filter"]?.string ?? "",
                    "exclude-filter":d.value["exclude-filter"]?.string ?? "", "exclude-type":d.value["exclude-type"]?.string ?? ""])
                for (j, item) in (d.value["payload"]?.sequence ?? []).enumerated() {
                    guard let dialer = item["dialer-proxy"] else { continue }
                    let excluded = filter.accepts(item["name"]?.string ?? "", type: item["type"]?.string ?? "") == false
                    add(dialer, .target, String(localized: "\(label) 的节点 #\(j + 1)", table: "Subscriptions"), d.kind, i, inactive: common || excluded)
                }
            case .ruleProviders:
                guard d.value["type"]?.string == "http" else { continue }
                add(d.value["proxy"], .target, String(localized: "规则集 #\(i + 1) 的下载代理", table: "Subscriptions"), .ruleProviders, i, download: true)
            case .rules: break
            }
        }
        for (i, rule) in (root["rules"]?.sequence ?? []).enumerated() {
            add(rule, .rule, "", .rules, i)
        }
        for (name, rules) in root["sub-rules"]?.mapping ?? [:] {
            for rule in rules.sequence ?? [] { add(rule, .rule, String(localized: "子规则"), sub: name.string) }
        }
        for listener in root["listeners"]?.sequence ?? [] { add(listener["proxy"], .target, String(localized: "入站监听", table: "Subscriptions")) }
        for tunnel in root["tunnels"]?.sequence ?? [] {
            add(tunnel["proxy"], .target, String(localized: "流量隧道", table: "Subscriptions"))
            add(tunnel, .tunnel, String(localized: "流量隧道", table: "Subscriptions"))
        }
        for field in ["route-address-set", "route-exclude-address-set"] {
            for entry in root["tun"]?[field]?.sequence ?? [] { add(entry, .provider, "TUN · " + field, requires: .route) }
        }
        for field in ["force-domain", "skip-domain", "skip-src-address", "skip-dst-address"] {
            for entry in root["sniffer"]?[field]?.sequence ?? [] {
                add(entry, .dnsFilter, "Sniffer · " + field, requires: field.hasSuffix("domain") ? .domain : .ip)
            }
        }
        guard let dns = root["dns"] else { return }
        func servers(_ node: Node?) {
            add(node, .dnsServer, String(localized: "DNS 服务器"))
            for entry in node?.sequence ?? [] { add(entry, .dnsServer, String(localized: "DNS 服务器")) }
        }
        for field in ["nameserver", "default-nameserver", "fallback", "proxy-server-nameserver", "direct-nameserver"] {
            servers(dns[field])
        }
        for field in ["nameserver-policy", "proxy-server-nameserver-policy"] {
            for (key, value) in dns[field]?.mapping ?? [:] {
                add(key, .dnsFilter, "DNS · " + field, requires: .domain)
                servers(value)
            }
        }
        let mode = dns["fake-ip-filter-mode"]?.string?.lowercased()
        for filter in dns["fake-ip-filter"]?.sequence ?? [] {
            add(filter, mode == "rule" ? .fakeRule : .dnsFilter, "DNS · fake-ip-filter", requires: .domain)
        }
    }

    private static func tokens(_ text: String, _ format: Format) -> [Token] {
        var result = [Token]()
        func append(_ part: Substring, provider: Bool = false) {
            let trimmed = part.drop(while: \.isWhitespace)
            guard let last = trimmed.lastIndex(where: { !$0.isWhitespace }) else { return }
            let range = trimmed.startIndex..<text.index(after: last)
            result.append(Token(key: Key(provider: provider ? .ruleProvider : .outbound, name: String(text[range])), range: range))
        }
        switch format {
        case .target: result.append(Token(key: Key(provider: .outbound, name: text), range: text.startIndex..<text.endIndex))
        case .proxyProvider: result.append(Token(key: Key(provider: .proxyProvider, name: text), range: text.startIndex..<text.endIndex))
        case .provider: append(text[...], provider: true)
        case .tunnel:
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count == 4 { append(parts[3]) }
        case .dnsServer:
            if let hash = text.firstIndex(of: "#") {
                for option in text[text.index(after: hash)...].split(separator: "&")
                    where !option.contains("=") && option != "RULES" && option != "h3" && option != "skip-cert-verify" {
                    append(option)
                }
            }
        case .dnsFilter:
            if text.lowercased().hasPrefix("rule-set:") {
                for name in text.dropFirst(9).split(separator: ",") { append(name, provider: true) }
            }
        case .fakeRule:
            let rule = ParsedRule(text)
            if rule.type == "RULE-SET" {
                for range in rule.providerRanges { append(text[range], provider: true) }
            }
        case .rule: break // Parsed with the rule grammar in scan.
        }
        return result
    }
}
