import CryptoKit
import Foundation
import WaylineRuntimeAPI
import WaylineDomain
import Yams

extension MihomoProxies {
    struct InlinePool {
        let members: [PoolMember]
        let health, overrides: Node?
    }

    struct PoolMember {
        let originalDigest: String
        let variant: String?
        let title, type: String
        let node: Node
        let bytes: Int
    }

    mutating func compileProviders(_ ids: [String]) throws -> [String: Node] {
        var sets = [String: Node]()
        // Keep original names across all pools in a mixed group.
        let groups = input.configuration.pools
        nativeGroups = Set(groups.keys.filter { group in
            groups[group]?.contains { resources[$0]?.type != "inline" } == true
        })
        for id in ids {
            guard let row = resources[id], let key = row.values["provider"] else { continue }
            if row.type != "inline" {
                if row.values["behavior"] != nil {
                    sets[try names.resolve(id)] = try providerDefinition(row, key: key, id: id)
                    continue
                }
                let name = try names.register(id, prefix: "pd")
                providers[name] = try providerDefinition(row, key: key, id: id)
                names.providerTitles[name] = key
                continue
            }
            guard let source = try YAML.parse(row.yaml)[key],
                  let payload = source["payload"]?.sequence, !payload.isEmpty else {
                throw CompilationDiagnostic("invalid_provider", String(localized: "请检查内联资源的定义及内容。", table: "Runtime"), resource: id)
            }
            if let behavior = row.values["behavior"] {
                sets[try names.resolve(id)] = try ruleProvider(source, id: id, behavior: behavior)
            } else {
                guard row.providerIssue == nil else {
                    throw CompilationDiagnostic("invalid_provider", String(localized: "请检查内联资源的定义及内容。", table: "Runtime"), resource: id)
                }
                names.providerTitles[id] = key
                pools[id] = try pool(source, id: id)
            }
        }
        return sets
    }

    private func providerDefinition(_ row: SourceRow, key: String, id: String) throws -> Node {
        let rule = row.values["behavior"] != nil
        let invalid = rule
            ? CompilationDiagnostic("invalid_rule_provider", String(localized: "规则集内容、格式或依赖不支持离线校验。", table: "Runtime"), resource: id)
            : CompilationDiagnostic("invalid_provider", String(localized: "请检查代理集合的地址、文件路径和加载选项。", table: "Runtime"), resource: id)
        guard let source = try YAML.parse(row.yaml)[key], let mapping = source.mapping,
              let uuid = UUID(uuidString: owner(id)), let doc = input.documents[uuid],
              ["file", "http"].contains(row.type),
              source["age-secret-key"] == nil, source["path-in-bundle"] == nil,
              source["override"]?["override-expr"] == nil else { throw invalid }
        let kept: Set<String> = rule ? ["type", "behavior", "format", "payload"] : ["type", "filter", "exclude-filter", "exclude-type", "health-check",
                                 "override", "dialer-proxy", "payload"]
        var fields = Node(mapping.filter { kept.contains($0.key.string ?? "") }.map { ($0.key, $0.value) })
        guard let root = doc.providerDirectory else { throw invalid }
        if row.type == "file" {
            guard let path = source["path"]?.string.flatMap(RuleProviderSettings.normalizedPath) else { throw invalid }
            fields["path"] = YAML.string(path)
            fields["wayline-directory"] = YAML.string(root + "/Providers")
        } else {
            fields["wayline-directory"] = YAML.string(root + "/ProviderCache")
            // A declared HTTP path scopes cache identity, never a writable host path.
            if rule, let path = source["path"] { fields["path"] = path }
            if !rule, (source["interval"]?.int ?? 0) == 0, let refresh = doc.providerRefresh {
                fields["wayline-refresh"] = YAML.string(String(Int64(refresh.timeIntervalSince1970 * 1000)))
            }
            for key in ["url", "header", "size-limit", "interval"] {
                if let value = source[key] { fields[key] = value }
            }
        }
        let dependencies = Set(input.configuration.dependencies[id] ?? [])
        func transport(_ target: String) -> String? {
            guard let token = local[owner(id)]?[Data(target.utf8)], dependencies.contains(token) else { return nil }
            return names.forward[token]
        }
        if row.type == "http", let proxy = source["proxy"] {
            guard let target = proxy.string else { throw invalid }
            if !target.isEmpty {
                let builtin = RuleChoices.builtins.contains(target)
                guard let mapped = builtin ? target : transport(target) else { throw invalid }
                fields["proxy"] = YAML.string(mapped)
            }
        }
        if rule { return fields }
        if row.origin == .original, !doc.local, !doc.nodeDNSPolicies.isEmpty {
            fields["wayline-node-policy"] = YAML.map(doc.nodeDNSPolicies.mapValues { YAML.list($0.map(YAML.string)) })
        }
        let fingerprint = input.settings.kernel.fingerprint
        if fingerprint != .automatic { fields["wayline-fingerprint"] = YAML.string(fingerprint.rawValue) }
        let dialer = source["override"]?["dialer-proxy"] ?? source["dialer-proxy"]
        if let dialer { fields["dialer-proxy"] = dialer }
        if let target = dialer?.string, !target.isEmpty, target != "DIRECT" {
            guard let mapped = transport(target) else { throw invalid }
            let name = YAML.string(mapped)
            fields["dialer-proxy"] = name
            if fields["override"]?["dialer-proxy"] != nil { fields["override"]?["dialer-proxy"] = name }
        } else if source["override"]?["dialer-proxy"] == nil, (dialer?.string ?? "").isEmpty,
                  let payload = source["payload"]?.sequence {
            // Only declared fallback rows can borrow this source's bindings.
            // Leave unmatched names to the native selection and member callback.
            var bound = Set<String>()
            fields["payload"] = YAML.list(payload.map { item in
                guard let target = item["dialer-proxy"]?.string, !target.isEmpty, target != "DIRECT",
                      let mapped = transport(target) else { return item }
                var row = item
                row["dialer-proxy"] = YAML.string(mapped)
                bound.insert(mapped)
                return row
            })
            if !bound.isEmpty { fields["wayline-payload-dialers"] = YAML.list(bound.sorted().map(YAML.string)) }
        }
        return fields
    }

    private mutating func ruleProvider(_ source: Node, id: String, behavior: String) throws -> Node {
        let invalid = CompilationDiagnostic("invalid_rule_provider", String(localized: "规则集内容、格式或依赖不支持离线校验。", table: "Runtime"), resource: id)
        guard RuleProviderSettings.behaviors.contains(behavior),
              ["yaml", "text"].contains(source["format"]?.string ?? "yaml"),
              let payload = source["payload"]?.sequence else { throw invalid }
        let rows = try payload.enumerated().map { index, node in
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            guard let text = node.string, !text.isEmpty, !text.contains(where: \.isNewline) else { throw invalid }
            if behavior == "classical" {
                let rule = ParsedRule(text, scope: .compiledClassical)
                needsCountry = needsCountry || rule.requiresGeodata
                guard rule.issue == nil, !rule.requiresOtherDatabase, !rule.requiresRematch else { throw invalid }
                if rule.requiresProcess && input.settings.kernel.processMode == .off {
                    throw CompilationDiagnostic("process_disabled", String(localized: "规则集需要启用进程识别。", table: "Runtime"), resource: id, index: index)
                }
            }
            return text
        }
        // Report would parse each classical predicate a second time. The
        // one-to-one map above preserves every row for the core count audit.
        if behavior != "classical" {
            let report = try RuleProviderSettings.Report.check(rows.joined(separator: "\n"), behavior: behavior)
            guard report.errors == 0, report.count == rows.count else { throw invalid }
        }
        return YAML.map(["type": "inline", "behavior": YAML.string(behavior), "payload": YAML.list(rows.map(YAML.string))])
    }

    // Bound amplification before materializing per-group copies. The final
    // serialized document (including quoting and indentation) is checked too.
    private static func scalarBytes(_ value: Node) -> Int {
        switch value {
        case .mapping(let pairs): pairs.reduce(0) { $0 + scalarBytes($1.key) + scalarBytes($1.value) }
        case .sequence(let items): items.reduce(0) { $0 + scalarBytes($1) }
        case .scalar(let scalar): scalar.string.utf8.count
        case .alias: 0 // YAML.parse rejects aliases.
        }
    }

    private func filter(_ source: Node) -> GroupSettings.Filter {
        GroupSettings.Filter(["filter": source["filter"]?.string ?? "",
                              "exclude-filter": source["exclude-filter"]?.string ?? "",
                              "exclude-type": source["exclude-type"]?.string ?? ""])
    }

    private func pool(_ source: Node, id: String) throws -> InlinePool {
        let invalid = CompilationDiagnostic("unsupported_pool", String(localized: "集合筛选、覆写或节点无法可靠展开。", table: "Runtime"), resource: id)
        let options = source["override"] ?? [:]
        guard var overrides = options.mapping, let payload = source["payload"]?.sequence else { throw invalid }
        // Resolve identity and transport before the dependency audit. Leave
        // adapter options on the provider for Mihomo's typed override.Apply.
        for key in ["additional-prefix", "additional-suffix", "proxy-name", "dialer-proxy"] {
            overrides[Node(key)] = nil
        }
        let adapterFields: Set<String> = [
            "tfo", "mptcp", "udp", "udp-over-tcp", "up", "down", "skip-cert-verify",
            "name-cert-verify", "ip-version", "interface-name", "routing-mark"
        ]
        guard overrides.keys.allSatisfy({ adapterFields.contains($0.string ?? "") }) else { throw invalid }
        let dialer = options["dialer-proxy"]?.string ?? source["dialer-proxy"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let replacements = try (options["proxy-name"]?.sequence ?? []).map { item in
            guard let pattern = item["pattern"]?.string, let regex = NameExpression(pattern),
                  let replacement = item["target"]?.string else { throw invalid }
            return (regex, replacement)
        }
        var members = [PoolMember]()
        let filter = filter(source)
        guard let segments = filter.include else { throw invalid }
        let items = Array(payload)
        var current = [Int: String](), used = [Data: Int](), renamed = Set<Data>()
        var remaining = YAML.byteLimit
        // v1.19.36 scans mutable mappings once per segment. A previous
        // override may make a later segment emit this same endpoint again.
        for pass in 0..<max(1, segments.count) {
            for (index, item) in items.enumerated() {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                guard let original = item["name"]?.string, let type = item["type"]?.string else { throw invalid }
                let title = current[index] ?? original
                guard title.utf8.count <= 4096 else { throw invalid }
                let key = Data(title.utf8)
                if used[key] == index { continue }
                guard let eligible = filter.eligible(title, type: type) else { throw invalid }
                if !eligible { continue }
                if !segments.isEmpty {
                    guard let hit = segments[pass].matches(title) else { throw invalid }
                    if !hit { continue }
                }
                if let previous = used[key] {
                    // An earlier override may now occupy another row's input
                    // name. Mihomo keeps the first hit. Reject only ambiguous
                    // original declarations, not a deterministic skipped row.
                    if items[previous]["name"]?.string?.utf8.elementsEqual(original.utf8) == true,
                       items[previous] != item {
                        throw CompilationDiagnostic("duplicate_pool_member", String(localized: "集合中存在重复或无效的节点名称。", table: "Runtime"), resource: id)
                    }
                    continue
                }
                used[key] = index
                var node = item
                if let dialer { node["dialer-proxy"] = YAML.string(dialer) }
                var alias = title
                for (pattern, replacement) in replacements {
                    guard let result = pattern.replacing(alias, with: replacement) else { throw invalid }
                    alias = result
                }
                alias = (options["additional-prefix"]?.string ?? "") + alias + (options["additional-suffix"]?.string ?? "")
                guard alias.utf8.count <= 4096 else { throw invalid }
                guard renamed.insert(Data(alias.utf8)).inserted, GroupSettings.validName(alias) else {
                    throw CompilationDiagnostic("duplicate_pool_member", String(localized: "集合中存在重复或无效的节点名称。", table: "Runtime"), resource: id)
                }
                let digest = Data(SHA256.hash(data: Data(original.utf8))).base64EncodedString()
                let variant = current[index] == nil ? nil : Data(SHA256.hash(data: key)).base64EncodedString()
                current[index] = alias
                let compiled = try proxy(node, name: "", id: id)
                let bytes = Self.scalarBytes(compiled)
                remaining -= bytes + alias.utf8.count
                guard remaining >= 0 else { throw invalid }
                members.append(.init(originalDigest: digest, variant: variant, title: alias, type: type, node: compiled, bytes: bytes))
            }
        }
        guard !members.isEmpty else { throw invalid }
        return InlinePool(members: members, health: source["health-check"], overrides: overrides.isEmpty ? nil : .mapping(overrides))
    }

    // Keep one instance per (group, provider) in original use order. Mihomo
    // inherits the first health URL before sorting, and registers explicit
    // group tasks against the include filter, before any exclusions.
    mutating func groupPools(_ id: String, source: Node, explicit: [String], fields: inout [String: Node]) throws
        -> [(title: String, name: String)] {
        let native = nativeGroups.contains(id)
        let refs = input.configuration.pools[id] ?? []
        let compatible = input.configuration.compatible[id] ?? []
        let healthOnly = compatible.filter(\.hidden)
        guard !refs.isEmpty || !healthOnly.isEmpty else { return [] }
        let unsupported = CompilationDiagnostic("unsupported_filter", String(localized: "集合的复杂筛选无法在离线编译中确认。", table: "Runtime"), resource: id)
        let filter = filter(source)
        let pattern = source["filter"]?.string ?? ""
        let hidden = input.configuration.excludedNames[id] ?? []
        let global = pattern.contains("\u{60}") && (refs.count > 1 || !explicit.isEmpty || !hidden.isEmpty)
        // The static preview has already applied exclusions to compatible
        // proxies. These names still occupy the first slot before exclusions.
        var titles = hidden.union(explicit.map { Data($0.utf8) })
        var seen = Set<String>()
        var use = [String]()
        var ranked = [Int: [String]]()
        var hiddenNames = Set<String>()
        var omitted = try healthOnly.map { try names.resolve($0.id) }.filter { hiddenNames.insert($0).inserted }
        // Aliases can share a runtime proxy. Never hide a selectable member
        // when rebuilding the exclusion list for health checks.
        for member in compatible where !member.hidden && !hiddenNames.isEmpty {
            guard try !hiddenNames.contains(names.resolve(member.id)) else { throw unsupported }
        }
        var visible = [Int: [(title: String, name: String)]]()
        var lastRank = -1, reordered = false, filtered = false
        let explicitNames = fields["proxies"]?.array(of: String.self) ?? []
        // Only global sorting deduplicates compatible slots. For a single
        // segment GroupBase preserves their weights directly from proxies.
        var visibleIDs = Set<String>()
        let repeated = !refs.isEmpty && compatible.contains {
            !$0.hidden && ($0.count > 1 || !visibleIDs.insert($0.id).inserted)
        }
        var total = explicitNames.count
        let url = source["url"]?.string ?? ""
        let groupHealth = !url.isEmpty
        if !native && groupHealth && !pattern.isEmpty && refs.contains(where: {
            pools[$0]?.health?["url"]?.string?.utf8.elementsEqual(url.utf8) != true
        }) {
            // Extra URL tasks trim and skip empty segments, unlike GroupBase.
            let parts = pattern.components(separatedBy: "\u{60}")
            guard parts.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }) else { throw unsupported }
        }
        var inlineTitles = [String: Node]()
        for pool in refs {
            if native && pools[pool] == nil {
                use.append(try names.resolve(pool))
                continue
            }
            guard let definition = pools[pool], seen.insert(pool).inserted,
                  let owner = UUID(uuidString: owner(pool)), input.configuration.versions[owner] != nil else {
                throw CompilationDiagnostic("invalid_pool_reference", String(localized: "策略组的集合引用失效或重复。", table: "Runtime"), resource: id)
            }
            let health = definition.health
            // Removing the last provider can also change the compatible health URL.
            let keepHealth = !(health?["url"]?.string ?? "").isEmpty || groupHealth
            var payload = [Node]()
            for member in definition.members {
                try Task.checkCancellation()
                guard let rank = native ? 0 : filter.rank(member.title) else { throw unsupported }
                let first = !native && rank >= 0 && (!global || titles.insert(Data(member.title.utf8)).inserted)
                guard let eligible = first ? filter.eligible(member.title, type: member.type, group: true) : false else { throw unsupported }
                if !native && !eligible && !keepHealth && !repeated { continue }
                let name = try names.registerMember(.init(source: owner, pool: pool, group: id, originalDigest: member.originalDigest, variant: member.variant))
                names.poolTitles[name] = member.title
                remainingPoolBytes -= member.bytes + name.utf8.count
                guard remainingPoolBytes >= 0 else { throw unsupported }
                var node = member.node
                node["name"] = YAML.string(name)
                payload.append(node)
                if native {
                    inlineTitles[name] = YAML.string(member.title)
                    continue
                }
                if rank < 0 { filtered = true; continue }
                reordered = reordered || rank < lastRank
                lastRank = rank
                ranked[rank, default: []].append(name)
                if eligible { visible[rank, default: []].append((member.title, name)) }
                else { omitted.append(name) }
            }
            if payload.isEmpty { continue }
            total += payload.count
            let provider = try names.register(id + ":pool:" + pool, prefix: "pp")
            var options: [String: Node] = ["type": "inline", "payload": YAML.list(payload)]
            options["health-check"] = health
            options["override"] = definition.overrides
            if let health { remainingPoolBytes -= Self.scalarBytes(health) }
            if let overrides = definition.overrides { remainingPoolBytes -= Self.scalarBytes(overrides) }
            guard remainingPoolBytes >= 0 else { throw unsupported }
            providers[provider] = YAML.map(options)
            use.append(provider)
        }
        if native {
            fields["use"] = YAML.list(use.map(YAML.string))
            if fields["wayline-titles"] == nil { fields["wayline-titles"] = YAML.map(inlineTitles) }
            else {
                for (name, title) in inlineTitles { fields["wayline-titles"]?[name] = title }
            }
            return []
        }
        let extras = visible.keys.sorted().flatMap { visible[$0]! }
        if global && !explicit.isEmpty {
            let all = explicit + extras.map(\.title)
            guard Set(explicit.map { Data($0.utf8) }).count == explicit.count,
                  let order = GroupSettings.ordered(Array(all.indices), by: pattern, name: { all[$0] }),
                  order.starts(with: explicit.indices) else { throw unsupported }
        }

        // Only literal runtime IDs cross this boundary. Rebuild ordering only
        // when concatenating providers differs from native segment order.
        func literals(_ names: [String]) -> String {
            names.map { "^" + $0 + "$" }.joined(separator: "|")
        }
        filterBudget -= total * omitted.count
        let deduplicate = global && repeated
        if filtered || reordered || deduplicate {
            var parts = ranked.keys.sorted().map { ranked[$0]! }
            if deduplicate && parts.isEmpty {
                // All pool members were filtered. Split the complete prefix
                // into two nonempty segments so GroupBase still deduplicates.
                parts = [Array(explicitNames.prefix(1)), Array(explicitNames.dropFirst())]
            } else if deduplicate && parts.count == 1 {
                parts.insert(explicitNames, at: 0)
            } else if parts.count > 1 {
                parts[0].insert(contentsOf: explicitNames, at: 0)
            }
            filterBudget -= total * parts.reduce(0) { $0 + $1.count }
            guard filterBudget >= 0 else { throw unsupported }
            let expression = parts.isEmpty ? "^$" : parts.map(literals).joined(separator: "\u{60}")
            fields["filter"] = YAML.string(expression)
        }
        guard filterBudget >= 0 else { throw unsupported }
        if !omitted.isEmpty { fields["exclude-filter"] = YAML.string(literals(omitted)) }
        if !use.isEmpty { fields["use"] = YAML.list(use.map(YAML.string)) }
        return extras
    }
}
