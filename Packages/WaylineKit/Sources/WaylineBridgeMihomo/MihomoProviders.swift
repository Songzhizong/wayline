import CryptoKit
import Foundation
import WaylineRuntimeAPI
import WaylineDomain
import Yams

extension MihomoProxies {
    struct PoolMember {
        let title, name, type: String
        let node: Node
    }

    mutating func compileProviders(_ ids: [String]) throws -> [String: Node] {
        var sets = [String: Node]()
        for id in ids {
            guard let row = resources[id], let key = row.values["provider"] else { continue }
            guard row.type == "inline" else {
                throw CompilationDiagnostic("external_provider", String(localized: "外部集合或规则集尚未准备，不能离线编译。", table: "Runtime"), resource: id)
            }
            guard row.providerIssue == nil, let source = try YAML.parse(row.yaml)[key],
                  let payload = source["payload"]?.sequence, !payload.isEmpty else {
                throw CompilationDiagnostic("invalid_provider", String(localized: "请检查内联资源的定义及内容。", table: "Runtime"), resource: id)
            }
            let name = try names.resolve(id)
            if let behavior = row.values["behavior"] {
                sets[name] = try ruleProvider(source, id: id, behavior: behavior)
            } else {
                let members = try pool(source, id: id)
                pools[id] = members
                providers[name] = Self.inline(members)
            }
        }
        return sets
    }

    private func ruleProvider(_ source: Node, id: String, behavior: String) throws -> Node {
        let invalid = CompilationDiagnostic("invalid_rule_provider", String(localized: "规则集内容、格式或依赖不支持离线校验。", table: "Runtime"), resource: id)
        guard RuleProviderSettings.behaviors.contains(behavior),
              ["yaml", "text"].contains(source["format"]?.string ?? "yaml"),
              source.mapping?.allSatisfy({ ["type","behavior","payload","format"].contains($0.key.string) }) == true,
              let payload = source["payload"]?.sequence else { throw invalid }
        let rows = try payload.map { node in
            guard let text = node.string, !text.isEmpty, !text.contains(where: \.isNewline) else { throw invalid }
            if behavior == "classical" {
                let rule = ParsedRule(text, context: .classical)
                guard rule.issue == nil, !rule.requiresGeodata, !rule.requiresRematch,
                      !(rule.requiresProcess && input.settings.kernel.processMode == .off) else { throw invalid }
            }
            return text
        }
        let report = try RuleProviderSettings.Report.check(rows.joined(separator: "\n"), behavior: behavior)
        guard report.errors == 0, report.count == rows.count else { throw invalid }
        return YAML.map(["type": "inline", "behavior": YAML.string(behavior), "payload": YAML.list(rows.map(YAML.string))])
    }

    private static func inline(_ members: [PoolMember]) -> Node {
        YAML.map(["type": "inline", "payload": YAML.list(members.map(\.node))])
    }

    private static let poolFields: Set<String> = [
        "type", "filter", "exclude-filter", "exclude-type", "payload", "dialer-proxy", "override"
    ]
    private static let overrideFields: Set<String> = [
        "tfo", "mptcp", "udp", "udp-over-tcp", "up", "down", "dialer-proxy",
        "skip-cert-verify", "name-cert-verify", "ip-version", "additional-prefix", "additional-suffix", "proxy-name"
    ]

    private mutating func pool(_ source: Node, id: String) throws -> [PoolMember] {
        let invalid = CompilationDiagnostic("unsupported_pool", String(localized: "集合筛选、覆写或节点无法可靠展开。", table: "Runtime"), resource: id)
        let options = source["override"] ?? [:]
        guard source.mapping?.allSatisfy({ Self.poolFields.contains($0.key.string ?? "") }) == true,
              let fields = options.mapping, fields.allSatisfy({ Self.overrideFields.contains($0.key.string ?? "") }),
              let payload = source["payload"]?.sequence else { throw invalid }
        // A literal substring with a literal replacement has the same meaning in regexp2.
        // Leave anchors, captures and other regex syntax to a future engine-backed expansion.
        let replacements = try (options["proxy-name"]?.sequence ?? []).map { item in
            guard item.mapping?.count == 2, let pattern = item["pattern"]?.string, !pattern.isEmpty,
                  pattern.rangeOfCharacter(from: CharacterSet(charactersIn: #"\.*+?[](){}|^$"#)) == nil,
                  let replacement = item["target"]?.string, !replacement.contains("$") else { throw invalid }
            return (pattern, replacement)
        }
        var members = [PoolMember]()
        var original = Set<String>(), renamed = Set<String>()
        for (index, item) in payload.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            guard let title = item["name"]?.string, let type = item["type"]?.string else { throw invalid }
            guard try accepts(title, type: type, source: source, id: id, group: false) else { continue }
            // The upstream provider tests the original name, then applies the legacy
            // dialer and finally the override (an empty string clears the dialer).
            var node = item
            if let dialer = source["dialer-proxy"]?.string, !dialer.isEmpty { node["dialer-proxy"] = YAML.string(dialer) }
            for (key, value) in fields where !["additional-prefix","additional-suffix","proxy-name"].contains(key.string) {
                node[key] = value
            }
            var alias = title
            for (pattern, replacement) in replacements {
                guard alias.utf8.count <= 4096, replacement.utf8.count <= 4096 else { throw invalid }
                alias = alias.replacingOccurrences(of: pattern, with: replacement, options: .literal)
            }
            alias = (options["additional-prefix"]?.string ?? "") + alias + (options["additional-suffix"]?.string ?? "")
            guard alias.utf8.count <= 4096 else { throw invalid }
            guard original.insert(title).inserted, renamed.insert(alias).inserted, GroupSettings.validName(alias) else {
                throw CompilationDiagnostic("duplicate_pool_member", String(localized: "集合中存在重复或无效的节点名称。", table: "Runtime"), resource: id)
            }
            let digest = Data(SHA256.hash(data: Data(title.utf8))).base64EncodedString()
            let name = try names.register(id + ":member:" + digest, prefix: "n")
            let compiled = try proxy(node, name: name, id: id, inline: true)
            members.append(.init(title: alias, name: name, type: type, node: compiled))
        }
        guard !members.isEmpty else { throw invalid }
        return members
    }

    private func accepts(_ title: String, type: String, source: Node, id: String, group: Bool) throws -> Bool {
        let include = source["filter"]?.string ?? ""
        let exclude = source["exclude-filter"]?.string ?? ""
        let types = source["exclude-type"]?.string ?? ""
        // Multiple ordered expressions can reorder explicit members too.
        guard !include.contains("`"), let matches = GroupSettings.matches(include, title),
              let removed = exclude.isEmpty ? false : GroupSettings.matches(exclude, title) else {
            throw CompilationDiagnostic("unsupported_filter", String(localized: "集合的复杂筛选无法在离线编译中确认。", table: "Runtime"), resource: id)
        }
        if group {
            let row = SourceRow(id: 0, title: title, type: type, detail: "", values: ["name": title], yaml: "")
            return matches && !removed && GroupSettings.inclusion(of: row, in: [
                "include-all-proxies": "true", "exclude-type": types
            ]) == true
        }
        return matches && !removed && !types.lowercased().split(separator: "|").contains(Substring(type.lowercased()))
    }

    /// A group-specific subset keeps the provider semantics and never filters
    /// opaque runtime names or changes the membership of a second group.
    mutating func groupPools(_ id: String, source: Node) throws -> ([String], [PoolMember]) {
        var use = [String]()
        var extras = [PoolMember]()
        var seen = Set<String>()
        for pool in input.configuration.pools[id] ?? [] {
            guard let members = pools[pool], seen.insert(pool).inserted else {
                throw CompilationDiagnostic("invalid_pool_reference", String(localized: "策略组的集合引用失效或重复。", table: "Runtime"), resource: id)
            }
            var included = try members.filter { try accepts($0.title, type: $0.type, source: source, id: id, group: true) }
            if included.isEmpty { continue }
            if included.count == members.count {
                use.append(try names.resolve(pool))
            } else {
                let subset = id + ":subset:" + pool
                let name = try names.register(subset, prefix: "pp")
                included = try included.map { member in
                    let key = try names.register(subset + ":" + member.name, prefix: "n")
                    var node = member.node
                    node["name"] = YAML.string(key)
                    return PoolMember(title: member.title, name: key, type: member.type, node: node)
                }
                providers[name] = Self.inline(included)
                use.append(name)
            }
            extras += included
        }
        return (use, extras)
    }
}
