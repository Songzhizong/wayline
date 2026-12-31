import CryptoKit
import Foundation
import WaylineRuntimeAPI
import WaylineApplication
import WaylineDomain
import Yams

enum YAML {
    static func string(_ value: String) -> Node { Node(value, .implicit, .doubleQuoted) }
    static func map(_ fields: [String: Node]) -> Node {
        Node(fields.sorted { $0.key < $1.key }.map { (Node($0.key), $0.value) })
    }
    static func list(_ items: [Node]) -> Node { Node(items) }

    static let byteLimit = CoreProcess.configurationByteLimit

    static let invalid = CompilationDiagnostic("invalid_yaml", String(localized: "运行资源格式无效、字段重复或超出安全限制。", table: "Runtime"))

    static func parse(_ text: String) throws -> Node {
        // Yams stores weak anchors on nodes. Retain the parser until validation
        // finishes so aliases cannot silently become repeated subtrees.
        guard text.utf8.count <= byteLimit, let parser = try? Yams.Parser(yaml: text),
              let root = try? parser.singleRoot() else { throw invalid }
        defer { withExtendedLifetime(parser) {} }
        try validate(root)
        return root
    }

    static func validate(_ root: Node) throws {
        func validate(_ node: Node, depth: Int) throws {
            guard depth <= 64, node.anchor == nil else { throw invalid }
            switch node {
            case .alias: throw invalid
            case .mapping(let mapping):
                var keys = Set<String>()
                for (key, value) in mapping {
                    guard key.anchor == nil, case .scalar(let scalar) = key, scalar.string != "<<", keys.insert(scalar.string).inserted else {
                        throw invalid
                    }
                    try validate(value, depth: depth + 1)
                }
            case .sequence(let items):
                for item in items { try validate(item, depth: depth + 1) }
            case .scalar: break
            }
        }
        try validate(root, depth: 0)
    }
}

struct CompilationRevision: Sendable {
    let sources: [UUID: EffectiveConfiguration.SourceVersion]
    /// Selected provider declarations, independent of native updates. For in-memory recovery checks only.
    let providers: [String: Data]
    let library: UUID
    let rules: UUID
    let services: UUID?
    let mode: RoutingMode
    // Includes effective listener, authentication and kernel settings. Never log this digest.
    var contentDigest: Data
}

/// Sensitive, in-memory candidate. Validation never installs or activates it.
struct MihomoCompilation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var yaml: Data
    let country: CountrySnapshot?
    let names: RuntimeNames
    var pins: [String: String]
    // The pinned HTTP vehicle allows 20 s, plus process launch and validation.
    var startupTimeout: Duration {
        let rules = providerPositions.contains { $0.remote }
        return .seconds(15 + (names.nativeGroups.isEmpty ? 0 : 20) + (rules ? 20 : 0))
    }
    struct Selection: Sendable {
        let base: Data
        let group, member: String
    }
    var selection: Selection?

    // Keep rollback and the next single-selection comparison on the same
    // defaults as the live graph. Never replay a retired provider pin.
    mutating func retire(_ resets: [String: String]) throws -> [String: String] {
        let matching = resets.filter { pins[$0.key] == $0.value && names.nativeGroups.contains($0.key) }
        guard !matching.isEmpty else { return [:] }
        var root = try YAML.parse(String(decoding: yaml, as: UTF8.self))
        var removed = [String: String]()
        for (i, row) in (root["proxy-groups"]?.sequence ?? []).enumerated() {
            guard let name = row["name"]?.string, let pin = matching[name],
                  let token = names.reverse[name]?.first, token.hasPrefix("group:") else { continue }
            removed[String(token.dropFirst(6))] = pin
            guard var mapping = row.mapping else { throw RuntimeFailure.mismatch }
            mapping["wayline-selected"] = nil
            root["proxy-groups"]?[i] = .mapping(mapping)
            pins[name] = nil
        }
        guard removed.count == matching.count else { throw RuntimeFailure.mismatch }
        yaml = Data(try Yams.serialize(node: root, width: -1, allowUnicode: true, sortKeys: true).utf8)
        revision.contentDigest = Data(SHA256.hash(data: yaml + (country?.digest ?? Data())))
        selection = nil
        return removed
    }
    struct DialerEndpoint: Sendable {
        let id, relay, host: String
        let port: Int
    }
    let dialerEndpoints: [DialerEndpoint]
    let proxyOrigins: [String?]
    let rules: [RuleOrigin]
    let subrules: [String: [RuleOrigin]]
    struct SourcePosition: Sendable {
        let origin: ResourceOrigin
        let offset: Int
    }
    /// Indexed by the merged source index in RuleOrigin.configuration and its guards.
    let sourcePositions: [SourcePosition]
    struct RuleGroup: Sendable {
        let source: UUID
        let index: Int
        let count: Int
        var remote = false
    }
    let providerPositions: [RuleGroup]
    let subrulePositions: [RuleGroup]
    var revision: CompilationRevision
    let warnings: [CompilationDiagnostic]
    var description: String { "MihomoCompilation(已隐藏)" }
    var debugDescription: String { description }
}

enum MihomoCompiler {
    static func compile(_ input: RuntimeConfiguration, measurement: Bool = false, preview: Bool = false, previous: MihomoCompilation? = nil, loadCountry: () throws -> Data? = { nil }) throws -> MihomoCompilation {
        do {
            return try build(input, measurement: measurement, preview: preview, previous: previous, loadCountry: loadCountry)
        } catch let issue as CompilationDiagnostic {
            throw issue
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Yams and parser errors can contain complete input scalars.
            throw CompilationDiagnostic("invalid_input", String(localized: "无法读取配置快照或生成运行配置。", table: "Runtime"))
        }
    }

    private static func build(_ input: RuntimeConfiguration, measurement: Bool, preview: Bool, previous: MihomoCompilation?, loadCountry: () throws -> Data?) throws -> MihomoCompilation {
        try Task.checkCancellation()
        let plan = input.configuration
        let stale = CompilationDiagnostic("stale", String(localized: "配置来源或个人库已变更，请重新组合。", table: "Runtime"))
        guard input.library.revision == plan.libraryRevision, input.library.ruleSet.revision == plan.ruleRevision,
              input.library.services.revision == plan.serviceRevision else { throw stale }
        if let id = plan.unresolvedGroups.sorted().first {
            throw CompilationDiagnostic("unresolved_filter", String(localized: "无法完整计算策略组筛选结果。", table: "Runtime"), resource: id)
        }
        var resources = [String: SourceRow]()
        var kinds = [String: ResourceKind]()
        var providerOwners = [String: UUID]()
        var providerDigests = [String: Data]()
        for owner in plan.versions.keys.sorted() {
            guard let doc = input.documents[owner], doc.id == owner,
                  let selected = try? plan.resources(in: doc) else { throw stale }
            for kind in ResourceKind.allCases where kind != .rules {
                for row in selected[kind] ?? [] {
                    let id = (kind == .groups ? "group:" : "") + ConfigurationCatalog.identity(doc, row, kind)
                    guard resources.updateValue(row, forKey: id) == nil else {
                        throw CompilationDiagnostic("duplicate_identity", String(localized: "同一来源内资源身份重复。", table: "Runtime"), resource: id)
                    }
                    kinds[id] = kind
                    if kind == .ruleProviders { providerOwners[id] = owner }
                    if kind.isProvider { providerDigests[id] = Data(SHA256.hash(data: Data(row.yaml.utf8))) }
                }
            }
        }
        var names = try RuntimeNames(input, kinds: kinds)
        var fields = try MihomoSettings.compile(input)
        let proxies = try MihomoProxies.compile(input, resources: resources, names: &names, measurement: measurement, preview: preview)
        let routes = try MihomoRules.compile(input, names: names)
        // External classical rows are unknown until Initial and can change on refresh.
        let usesCountry = routes.needsCountry || proxies.needsCountry || providerOwners.keys.contains {
            resources[$0]?.type != "inline" && resources[$0]?.values["behavior"] == "classical"
        }
        let country = usesCountry ? try loadCountry().map(CountrySnapshot.init) : nil
        for section in [proxies.fields, routes.fields] {
            try fields.merge(section) { _, _ in throw CompilationDiagnostic("duplicate_section", String(localized: "运行配置区块冲突。", table: "Runtime")) }
        }
        let root = YAML.map(fields)
        try YAML.validate(root)
        try audit(root, count: routes.rules.count)
        let text = try Yams.serialize(node: root, width: -1, allowUnicode: true, sortKeys: true)
        guard text.utf8.count <= YAML.byteLimit else { throw YAML.invalid }
        try Task.checkCancellation()
        let yaml = Data(text.utf8)
        let revision = CompilationRevision(sources: plan.versions, providers: providerDigests, library: plan.libraryRevision, rules: plan.ruleRevision, services: plan.serviceRevision,
                                           mode: plan.mode,
                                           contentDigest: Data(SHA256.hash(data: yaml + (country?.digest ?? Data()))))
        var warnings = [CompilationDiagnostic]()
        if plan.rules?.truncated == true {
            warnings.append(.init("truncated_rules", String(localized: "已忽略无条件兜底之后的规则。", table: "Runtime")))
        }
        let positions: [MihomoCompilation.SourcePosition]
        if let bound = plan.rules, let doc = input.documents[bound.source] {
            positions = doc[.rules].prefix(bound.rows.count + (bound.fallbackIndex == nil ? 0 : 1))
                .map { .init(origin: doc.ruleOrigin($0), offset: $0.offset) }
        } else {
            positions = []
        }
        // Group ordinals on the wire use the sorted ASCII runtime names.
        // Keep the source's own ordinals even when definitions are filtered out.
        var providerPositions = [MihomoCompilation.RuleGroup]()
        let providers = root["rule-providers"]?.mapping ?? [:]
        for name in providers.keys.compactMap(\.string).sorted() {
            guard let id = names.reverse[name]?.first, let owner = providerOwners[id], let row = resources[id] else { throw stale }
            let count = providers[name]?["payload"]?.sequence?.count ?? 0
            providerPositions.append(.init(source: owner, index: row.id, count: count, remote: row.type == "http"))
        }
        var subrulePositions = [MihomoCompilation.RuleGroup]()
        if let bound = plan.rules, !routes.subrules.isEmpty, let doc = input.documents[bound.source] {
            var positions = [String: Int]()
            for (index, key) in doc.subRuleNames.enumerated() where bound.subrules[key] != nil {
                positions[try names.resolve("sub:" + key)] = index
            }
            for name in routes.subrules.keys.sorted() {
                guard let index = positions[name], let count = routes.subrules[name]?.count else { throw stale }
                subrulePositions.append(.init(source: doc.id, index: index, count: count))
            }
        }
        var pins = [String: String]()
        for group in root["proxy-groups"]?.sequence ?? [] {
            guard let name = group["name"]?.string else { continue }
            if let member = group["wayline-selected"]?.string ?? (names.nativeGroups.contains(name) ? nil : group["default-selected"]?.string) {
                pins[name] = member
            }
        }
        let nodes = root["proxies"]?.sequence ?? []
        let proxyOrigins = nodes.map { node in
            node["name"]?.string.flatMap { names.reverse[$0]?.first }
        }
        let endpoints = nodes.compactMap { proxy -> MihomoCompilation.DialerEndpoint? in
            guard let relay = proxy["dialer-proxy"]?.string, !relay.isEmpty, relay != "DIRECT",
                  let host = proxy["server"]?.string, !host.isEmpty,
                  let port = proxy["port"]?.string.flatMap(Int.init),
                  let name = proxy["name"]?.string, let id = names.reverse[name]?.first else { return nil }
            return .init(id: id, relay: relay, host: host, port: port)
        }
        // Reverse a single pin on the already audited tree. Only an exact match
        // with the running bytes can bypass a separate offline compilation.
        var selection: MihomoCompilation.Selection?
        if let previous, previous.country?.digest == country?.digest, previous.pins != pins {
            let changes = pins.filter { previous.pins[$0.key] != $0.value }
            if changes.count == 1, let (group, member) = changes.first, !member.isEmpty,
               previous.pins[group]?.isEmpty == false || names.nativeGroups.contains(group),
               let index = root["proxy-groups"]?.sequence?.firstIndex(where: { $0["name"]?.string == group }),
               var row = root["proxy-groups"]?[index]?.mapping {
                var restored = root
                row[names.nativeGroups.contains(group) ? "wayline-selected" : "default-selected"] = previous.pins[group].map(YAML.string)
                restored["proxy-groups"]?[index] = .mapping(row)
                if let encoded = try? Yams.serialize(node: restored, width: -1, allowUnicode: true, sortKeys: true),
                   previous.yaml.elementsEqual(encoded.utf8) {
                    selection = .init(base: previous.revision.contentDigest, group: group, member: member)
                }
            }
        }
        names.hideHealthDependencies(plan.healthOnly)
        return .init(yaml: yaml, country: country, names: names, pins: pins, selection: selection, dialerEndpoints: endpoints,
                     proxyOrigins: proxyOrigins,
                     rules: routes.rules, subrules: routes.subrules,
                     sourcePositions: positions, providerPositions: providerPositions, subrulePositions: subrulePositions,
                     revision: revision, warnings: warnings)
    }

    /// Check the emitted graph too. Provider expansion, aliases and cloned chain exits
    /// can introduce edges that did not exist in the static catalog.
    private static func audit(_ root: Node, count: Int) throws {
        let invalid = CompilationDiagnostic("invalid_output", String(localized: "生成的规则、出口或依赖不完整。", table: "Runtime"))
        guard root["mode"]?.string == "rule", let rows = root["rules"]?.sequence,
              rows.count == count, rows.last?.string?.hasPrefix("MATCH,") == true,
              !rows.dropLast().contains(where: { $0.string?.hasPrefix("MATCH,") == true }) else { throw invalid }
        let builtins = Set(["DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE"])
        var edges = [String: Set<String>]()
        func add(_ node: Node, targets: [String]) throws {
            guard let name = node["name"]?.string, name.hasPrefix("wl_"), edges[name] == nil else { throw invalid }
            edges[name] = Set(targets).subtracting(builtins)
        }
        func addProxy(_ node: Node) throws {
            try add(node, targets: [node["dialer-proxy"]?.string].compactMap { $0 })
        }
        for node in root["proxies"]?.sequence ?? [] { try addProxy(node) }
        for (name, pool) in root["proxy-providers"]?.mapping ?? [:] {
            if let key = name.string, key.hasPrefix("wl_pd_") {
                var targets = Set(pool["wayline-payload-dialers"]?.array(of: String.self) ?? [])
                if let relay = pool["dialer-proxy"]?.string, !relay.isEmpty { targets.insert(relay) }
                edges[key] = targets.subtracting(builtins)
                continue
            }
            for node in pool["payload"]?.sequence ?? [] { try addProxy(node) }
        }
        for group in root["proxy-groups"]?.sequence ?? [] {
            var targets = group["proxies"]?.array(of: String.self) ?? []
            for pool in group["use"]?.array(of: String.self) ?? [] {
                if pool.hasPrefix("wl_pd_") { targets.append(pool); continue }
                guard let payload = root["proxy-providers"]?[pool]?["payload"]?.sequence else { throw invalid }
                targets += payload.compactMap { $0["name"]?.string }
            }
            guard !targets.isEmpty else { throw invalid }
            // groupPools already resolved the selectable members. Include
            // hidden health and fallback edges here even when not selected.
            if let fallback = group["empty-fallback"]?.string { targets.append(fallback) }
            try add(group, targets: targets)
        }
        var dependents = [String: [String]]()
        for (id, children) in edges {
            for child in children {
                guard edges[child] != nil else { throw invalid }
                dependents[child, default: []].append(id)
            }
        }
        var leaves = edges.keys.filter { edges[$0]?.isEmpty == true }
        while let leaf = leaves.popLast() {
            edges[leaf] = nil
            for parent in dependents[leaf] ?? [] {
                edges[parent]?.remove(leaf)
                if edges[parent]?.isEmpty == true { leaves.append(parent) }
            }
        }
        guard edges.isEmpty else {
            throw CompilationDiagnostic("runtime_cycle", String(localized: "展开后的代理、集合或策略组存在循环引用。", table: "Runtime"))
        }
    }
}
