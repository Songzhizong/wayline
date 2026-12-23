import Foundation
import WaylineRuntimeAPI
import WaylineApplication
import WaylineDomain
import Yams

/// Definitions are limited to the exact resources selected by the composer. Display names
/// are resolved only in their owning source, never in a global name table.
struct MihomoProxies {
    let input: RuntimeConfiguration
    let resources: [String: SourceRow]
    var names: RuntimeNames
    var pools = [String: [PoolMember]]()
    var needsCountry = false
    var providers = [String: Node]()
    private var local = [String: [String: String]]()
    private var proxies = [String: Node]()
    private var groupDefinitions = [String: Node]()
    private var plan: EffectiveConfiguration { input.configuration }

    static func compile(_ input: RuntimeConfiguration, resources: [String: SourceRow],
                        names: inout RuntimeNames) throws -> (fields: [String: Node], needsCountry: Bool) {
        var compiler = Self(input: input, resources: resources, names: names)
        let output = try compiler.compile()
        names = compiler.names
        return (output, compiler.needsCountry)
    }

    private mutating func compile() throws -> [String: Node] {
        var output = [String: Node]()
        let ids = resources.keys.sorted()
        for id in ids {
            guard let row = resources[id], row.values["provider"] == nil else { continue }
            let key = row.key(id.hasPrefix("group:") ? .groups : .nodes)
            guard local[owner(id), default: [:]].updateValue(id, forKey: key) == nil else {
                throw CompilationDiagnostic("duplicate_proxy", String(localized: "同一来源内的出口名称重复。", table: "Runtime"), resource: id)
            }
        }
        for id in ids {
            try Task.checkCancellation()
            guard let row = resources[id], row.values["provider"] == nil else { continue }
            let node = try YAML.parse(row.yaml)
            if id.hasPrefix("group:") {
                groupDefinitions[id] = node
            } else {
                let name = try names.resolve(id)
                proxies[name] = try proxy(node, name: name, id: id)
            }
        }
        try personal()
        let sets = try compileProviders(ids)
        let groups = try plan.members.keys.sorted().map { try group($0) }
        if !proxies.isEmpty { output["proxies"] = YAML.list(proxies.keys.sorted().compactMap { proxies[$0] }) }
        if !groups.isEmpty { output["proxy-groups"] = YAML.list(groups) }
        if !providers.isEmpty { output["proxy-providers"] = YAML.map(providers) }
        if !sets.isEmpty { output["rule-providers"] = YAML.map(sets) }
        return output
    }

    private func owner(_ id: String) -> String {
        String((id.hasPrefix("group:") ? id.dropFirst(6) : id[...]).prefix { $0 != ":" })
    }

    private mutating func personal() throws {
        let key = PersonalLibrary.key
        let library = input.library
        for server in library.servers where plan.dependencies[key(server.id)] != nil {
            let id = key(server.id)
            let name = try names.resolve(id)
            let node = try YAML.parse(server.yaml)
            proxies[name] = try proxy(node, name: name, id: id)
            if let title = node["name"]?.string { local["personal", default: [:]][title] = id }
        }
        for link in library.links where plan.dependencies[key(link.id)] != nil {
            let id = key(link.id)
            guard try proxies[names.resolve(id)] != nil else {
                throw CompilationDiagnostic("missing_link", String(localized: "个人代理引用的节点不可用。", table: "Runtime"), resource: id)
            }
            local["personal", default: [:]][link.name] = id
        }
        for chain in library.chains where plan.dependencies[key(chain.id)] != nil {
            let id = key(chain.id)
            let name = try names.resolve(id)
            guard let hops = plan.dependencies[id], hops.count == 2 else {
                throw CompilationDiagnostic("invalid_chain", String(localized: "代理链节点引用不完整。", table: "Runtime"), resource: id)
            }
            let relay = try names.resolve(hops[0])
            let exit = try names.resolve(hops[1])
            guard relay != exit, proxies[relay] != nil, var node = proxies[exit], node["dialer-proxy"] == nil else {
                throw CompilationDiagnostic("invalid_chain", String(localized: "代理链需要两个不同且有效的独立服务器。", table: "Runtime"), resource: id)
            }
            node["name"] = YAML.string(name)
            node["dialer-proxy"] = YAML.string(relay)
            proxies[name] = node
            local["personal", default: [:]][chain.name] = id
        }
        for entry in library.groups {
            let id = "group:" + key(entry.id)
            if plan.members[id] != nil { groupDefinitions[id] = try YAML.parse(entry.yaml) }
        }
    }

    // Keep identities and dependencies scoped to the source. The signed core
    // checks file access before Mihomo parses protocol-specific options.
    func proxy(_ original: Node, name: String, id: String) throws -> Node {
        let invalid = CompilationDiagnostic("invalid_proxy", String(localized: "节点协议、参数或嵌套字段不受支持。", table: "Runtime"), resource: id)
        guard let type = original["type"]?.string, let mapping = original.mapping else { throw invalid }
        let settings = NodeSettings(type)
        var fields = [String: String]()
        for (field, value) in mapping {
            guard let key = field.string, !["certificate", "ca"].contains(key.lowercased()),
                  key.lowercased() != "private-key" || type == "wireguard" else { throw invalid }
            if key == "headers", value.mapping?.allSatisfy({ entry in
                entry.value.scalar != nil || entry.value.sequence?.allSatisfy { $0.scalar != nil } == true
            }) != true { throw invalid }
            if key == "dialer-proxy", value.scalar == nil { throw invalid }
            fields[key] = value.tag == Tag(.bool) ? value.bool.map(String.init) : value.string
        }
        var node = original
        node["name"] = YAML.string(name)
        if let dialer = fields["dialer-proxy"] {
            if dialer.isEmpty, var mapping = node.mapping {
                mapping["dialer-proxy"] = nil
                node = .mapping(mapping)
            } else if dialer != "DIRECT" {
                guard let token = local[owner(id)]?[dialer], plan.dependencies[id]?.contains(token) == true else {
                    throw CompilationDiagnostic("invalid_dialer", String(localized: "拨号代理不在有效依赖中。", table: "Runtime"), resource: id)
                }
                node["dialer-proxy"] = YAML.string(try names.resolve(token))
            }
        }
        let fingerprint = input.settings.kernel.fingerprint
        if fingerprint != .automatic, settings.clientFingerprint, settings.secure(fields), node["client-fingerprint"] == nil {
            node["client-fingerprint"] = YAML.string(fingerprint.rawValue)
        }
        return node
    }

    private static let groupKeys: Set<String> = [
        "type", "strategy", "hash-key", "interval", "timeout", "lazy", "max-failed-times", "tolerance",
        "disable-udp", "expected-status", "hidden", "url"
    ]
    private static let rebuilt: Set<String> = [
        "name", "proxies", "use", "default-selected", "empty-fallback", "filter", "exclude-filter",
        "exclude-type", "include-all", "include-all-proxies", "include-all-providers", "icon"
    ]

    private mutating func group(_ id: String) throws -> Node {
        let invalid = CompilationDiagnostic("invalid_group", String(localized: "策略组类型、测速地址或参数不受支持。", table: "Runtime"), resource: id)
        let source = groupDefinitions[id] ?? (id.hasSuffix(":auto") ? ["type": "select"] : [:])
        guard let type = source["type"]?.string, GroupSettings.types.contains(type) else { throw invalid }
        var fields = ["name": YAML.string(try names.resolve(id))]
        for (key, value) in source.mapping ?? [:] {
            guard let key = key.string else { throw invalid }
            if Self.rebuilt.contains(key) { continue }
            // Drop display metadata and deprecated group options. Only the
            // settings read by the bundled group parser need to cross the bridge.
            guard Self.groupKeys.contains(key) else { continue }
            guard value.scalar != nil else { throw invalid }
            if key == "url", let address = value.string, !address.isEmpty {
                guard KernelSettings.validTestAddress(address) else { throw invalid }
            }
            fields[key] = value
        }
        let members = try (plan.members[id] ?? []).map { try names.resolve($0) }
        guard Set(members).count == members.count else {
            throw CompilationDiagnostic("duplicate_member", String(localized: "策略组中的多个引用指向同一节点。", table: "Runtime"), resource: id)
        }
        if !members.isEmpty { fields["proxies"] = YAML.list(members.map(YAML.string)) }
        let (use, extras) = try groupPools(id, source: source)
        if !use.isEmpty { fields["use"] = YAML.list(use.map(YAML.string)) }
        // A provider may supply its own URL. Never send the user's private
        // manual test URL to a subscription's health checker.
        if (fields["url"]?.string ?? "").isEmpty && (type != "select" || (fields["interval"]?.int ?? 0) > 0),
           !use.contains(where: { !(providers[$0]?["health-check"]?["url"]?.string ?? "").isEmpty }) {
            fields["url"] = YAML.string(KernelSettings.SpeedTest.defaultURL)
        }
        let original = resources[id].map { row in
            guard let uuid = UUID(uuidString: owner(id)), let doc = input.documents[uuid], doc.enabled else { return true }
            return doc.links.groups[row.title]?.keepOriginal != false
        } ?? true
        var fallback = "REJECT"
        if original, let target = source["empty-fallback"]?.string, !target.isEmpty {
            if ["DIRECT", "REJECT", "REJECT-DROP"].contains(target) { fallback = target }
            else if let token = local[owner(id)]?[target], !token.hasPrefix("group:"),
                    plan.dependencies[id]?.contains(token) == true {
                fallback = try names.resolve(token)
            } else {
                throw CompilationDiagnostic("unsafe_fallback", String(localized: "空组回退出口失效或可能造成意外直连。", table: "Runtime"), resource: id)
            }
        }
        if members.isEmpty && extras.isEmpty {
            guard original, !plan.pinnedGroups.contains(id), plan.pools[id]?.isEmpty == false else {
                throw CompilationDiagnostic("empty_group", String(localized: "策略组没有可用成员。", table: "Runtime"), resource: id)
            }
            fields["proxies"] = YAML.list([YAML.string(fallback)])
            if type == "select" { fields["default-selected"] = YAML.string(fallback) }
        } else if type == "select" {
            let preferred = original && !plan.pinnedGroups.contains(id) ? source["default-selected"]?.string : nil
            let selected: String
            if let choice = plan.selections[id] {
                // The static preview could only see the explicit candidates.
                if let preferred, !preferred.isEmpty, extras.contains(where: { $0.title == preferred }) {
                    throw CompilationDiagnostic("ambiguous_default", String(localized: "集合展开后默认成员重名，请明确选择成员。", table: "Runtime"), resource: id)
                }
                selected = try names.resolve(choice)
                guard members.contains(selected) else { throw invalid }
            } else if let preferred, !preferred.isEmpty {
                let hits = extras.filter { $0.title == preferred }
                guard hits.count <= 1, let match = hits.first ?? extras.first else { throw invalid }
                selected = match.name
            } else if let first = members.first ?? extras.first?.name {
                selected = first
            } else { throw invalid }
            fields["default-selected"] = YAML.string(selected)
        }
        fields["empty-fallback"] = YAML.string(fallback)
        return YAML.map(fields)
    }
}
