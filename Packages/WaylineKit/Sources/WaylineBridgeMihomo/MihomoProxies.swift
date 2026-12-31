import Foundation
import Network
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
    let preview: Bool
    var pools = [String: InlinePool]()
    var remainingPoolBytes = YAML.byteLimit
    var filterBudget = 1 << 25 // Keep in sync with WaylineCore.safeManifests.
    var needsCountry = false
    var nativeGroups = Set<String>()
    var providers = [String: Node]()
    var local = [String: [Data: String]]()
    private var personalTitles = [String: String]()
    private var proxies = [String: Node]()
    private var groupDefinitions = [String: Node]()
    private var plan: EffectiveConfiguration { input.configuration }

    static func compile(_ input: RuntimeConfiguration, resources: [String: SourceRow],
                        names: inout RuntimeNames, measurement: Bool, preview: Bool) throws -> (fields: [String: Node], needsCountry: Bool) {
        var compiler = Self(input: input, resources: resources, names: names, preview: preview)
        let output = try compiler.compile(measurement: measurement)
        names = compiler.names
        return (output, compiler.needsCountry)
    }

    private mutating func compile(measurement: Bool) throws -> [String: Node] {
        var output = [String: Node]()
        let ids = resources.keys.sorted()
        for id in ids {
            guard let row = resources[id], row.values["provider"] == nil else { continue }
            let key = row.key(id.hasPrefix("group:") ? .groups : .nodes)
            guard local[owner(id), default: [:]].updateValue(id, forKey: Data(key.utf8)) == nil else {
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
                do {
                    proxies[name] = try proxy(node, name: name, id: id)
                } catch let issue as CompilationDiagnostic {
                    // A measurement can omit an independent target, never a required hop.
                    guard measurement, issue.resource == id,
                          !plan.dependencies.values.contains(where: { $0.contains(id) }) else { throw issue }
                    names.removeProxy(id)
                }
            }
        }
        let chains = try personal(measurement: measurement)
        let sets = try compileProviders(ids)
        var groups = try chains + plan.members.keys.sorted().map { try group($0) }
        // One private entry per required target. It references the original
        // group, sharing its selector, provider updates and health checks.
        var required = Set(plan.personal.map(\.target))
        if plan.mode == .global { required.insert(plan.fallback) }
        for id in required.sorted() where plan.members[id] != nil {
            let target = try names.resolve(id)
            let entry = try names.route(id, requireProxy: true)
            guard entry != target else { continue }
            groups.append(YAML.map(["name": YAML.string(entry), "type": "select",
                                    "proxies": YAML.list([YAML.string(target)]),
                                    "empty-fallback": "REJECT", "wayline-require-proxy": "true"]))
        }
        if !proxies.isEmpty { output["proxies"] = YAML.list(proxies.keys.sorted().compactMap { proxies[$0] }) }
        if !groups.isEmpty { output["proxy-groups"] = YAML.list(groups) }
        if !providers.isEmpty { output["proxy-providers"] = YAML.map(providers) }
        if !sets.isEmpty { output["rule-providers"] = YAML.map(sets) }
        return output
    }

    func owner(_ id: String) -> String {
        String((id.hasPrefix("group:") ? id.dropFirst(6) : id[...]).prefix { $0 != ":" })
    }

    private mutating func personal(measurement: Bool) throws -> [Node] {
        var groups = [Node]()
        let key = PersonalLibrary.key
        let library = input.library
        for server in library.servers where plan.dependencies[key(server.id)] != nil {
            let id = key(server.id)
            let name = try names.resolve(id)
            let node = try YAML.parse(server.yaml)
            proxies[name] = try proxy(node, name: name, id: id)
            if let title = node["name"]?.string { personalTitles[id] = title }
        }
        for link in library.links where plan.dependencies[key(link.id)] != nil {
            let id = key(link.id)
            guard try proxies[names.resolve(id)] != nil else {
                throw CompilationDiagnostic("missing_link", String(localized: "个人代理引用的节点不可用。", table: "Runtime"), resource: id)
            }
            personalTitles[id] = link.name
        }
        for chain in library.chains where plan.dependencies[key(chain.id)] != nil {
            let id = key(chain.id)
            let name = try names.resolve(id)
            guard let hops = plan.dependencies[id], let last = hops.last, hops.count >= 2,
                  chain.mode != .fixed || hops.count == 2 else {
                throw CompilationDiagnostic("invalid_chain", String(localized: "代理链节点引用不完整。", table: "Runtime"), resource: id)
            }
            let exit = try names.resolve(last)
            var compiled = RuntimeNames.Chain(mode: chain.mode)
            for token in hops.dropLast() {
                let relay = try names.resolve(token)
                let validRelay = chain.relay.groupID != nil
                    ? chain.mode == .fixed && plan.members[token] != nil
                    : proxies[relay].map { $0["dialer-proxy"] == nil } == true
                guard relay != exit, validRelay,
                      var node = proxies[exit], node["dialer-proxy"] == nil else {
                    throw CompilationDiagnostic("invalid_chain", String(localized: "代理链需要两个不同且有效的独立服务器。", table: "Runtime"), resource: id)
                }
                let path = chain.mode == .fixed ? name : try names.registerPath(chain: id, relay: relay)
                node["name"] = YAML.string(path)
                node["dialer-proxy"] = YAML.string(relay)
                proxies[path] = node
                compiled.paths.append(.init(relay: token, name: path))
            }
            names.chains[id] = compiled
            if chain.mode != .fixed {
                // The listener-free measurement core only runs explicit HEAD requests.
                var fields = ["name": YAML.string(name), "proxies": YAML.list(compiled.paths.map { YAML.string($0.name) }),
                              "type": YAML.string(measurement ? "select" : chain.mode.rawValue),
                              "empty-fallback": YAML.string("REJECT")]
                if !measurement {
                    let test = input.settings.kernel.speedTest
                    let address = chain.testAddress ?? test.effectiveURL
                    guard (1...60).contains(test.timeout), !address.isEmpty, KernelSettings.validTestAddress(address) else {
                        throw CompilationDiagnostic("invalid_group", String(localized: "策略组类型、测速地址或参数不受支持。", table: "Runtime"), resource: id)
                    }
                    fields["url"] = YAML.string(address)
                    fields["interval"] = Node("60")
                    fields["timeout"] = Node(String(test.timeout * 1000))
                    fields["lazy"] = Node("false")
                    if chain.mode == .automatic { fields["tolerance"] = Node("30") }
                }
                groups.append(YAML.map(fields))
            }
            personalTitles[id] = chain.name
        }
        for entry in library.groups {
            let id = "group:" + key(entry.id)
            guard plan.members[id] != nil else { continue }
            var definition = try YAML.parse(entry.yaml)
            if entry.followGlobalTest == true, (definition["url"]?.string ?? "").isEmpty {
                definition["url"] = YAML.string(input.settings.kernel.speedTest.effectiveURL)
            }
            groupDefinitions[id] = definition
        }
        return groups
    }

    private func nodeServers(_ host: String, id: String) -> [String]? {
        guard resources[id]?.origin == .original, let source = UUID(uuidString: owner(id)),
              let doc = input.documents[source], !doc.local, !doc.nodeDNSPolicies.isEmpty,
              host.utf8.count <= 253, IPv4Address(host) == nil, IPv6Address(host) == nil else { return nil }
        let policies = doc.nodeDNSPolicies
        let domain = host.lowercased()
        if let exact = policies[domain] ?? policies["+." + domain] { return exact }
        // A leading * matches one label. A leading dot matches descendants,
        // and +. also matches the apex. Check the longest suffix first.
        var suffix = domain[...]
        while let dot = suffix.firstIndex(of: ".") {
            let tail = String(domain[dot...])
            if suffix.startIndex == domain.startIndex, let single = policies["*" + tail] { return single }
            if let match = policies[tail] ?? policies["+" + tail] { return match }
            suffix = domain[domain.index(after: dot)...]
        }
        return nil
    }

    // Keep identities and dependencies scoped to the source. The signed core
    // checks file access before Mihomo parses protocol-specific options.
    func proxy(_ original: Node, name: String, id: String) throws -> Node {
        let invalid = CompilationDiagnostic("invalid_proxy", String(localized: "节点协议、参数或嵌套字段不受支持。", table: "Runtime"), resource: id)
        guard let type = original["type"]?.string, let mapping = original.mapping else { throw invalid }
        if type == "ssh", id.hasPrefix("personal:") || original["private-key"] != nil {
            guard let keys = original["host-key"]?.sequence, !keys.isEmpty else {
                throw CompilationDiagnostic("ssh_host_key", String(localized: "未配置 SSH 主机公钥。", table: "Subscriptions"), resource: id)
            }
        }
        let settings = NodeSettings(type)
        var fields = [String: String]()
        for (field, value) in mapping {
            guard let key = field.string else { throw invalid }
            if key == "dialer-proxy", value.scalar == nil { throw invalid }
            fields[key] = value.tag == Tag(.bool) ? value.bool.map(String.init) : value.string
        }
        var node = original
        node["name"] = YAML.string(name)
        // This field is compiler-owned. Mihomo normalizes underscores and case.
        for (key, _) in mapping where key.string?.lowercased().replacingOccurrences(of: "_", with: "-") == "wayline-node-dns" {
            if var clean = node.mapping {
                clean[key] = nil
                node = .mapping(clean)
            }
        }
        let server = original["server"] ?? NodeSettings.serverAlias(in: fields.keys).flatMap { original[$0] }
        if let host = server?.string, (fields["dialer-proxy"] ?? "").isEmpty,
           let servers = nodeServers(host, id: id), !servers.isEmpty {
            node["wayline-node-dns"] = YAML.map(["host": YAML.string(host), "servers": YAML.list(servers.map(YAML.string))])
        }
        if let dialer = fields["dialer-proxy"] {
            if dialer.isEmpty, var mapping = node.mapping {
                // Clearing the exact key must not revive a shadowed alias.
                for key in mapping.keys where key.string?.lowercased().replacingOccurrences(of: "_", with: "-") == "dialer-proxy" {
                    mapping[key] = nil
                }
                node = .mapping(mapping)
            } else if dialer != "DIRECT" {
                guard let token = local[owner(id)]?[Data(dialer.utf8)], plan.dependencies[id]?.contains(token) == true else {
                    throw CompilationDiagnostic("invalid_dialer", String(localized: "拨号代理不在有效依赖中。", table: "Runtime"), resource: id)
                }
                node["dialer-proxy"] = YAML.string(try names.resolve(token))
            }
        }
        let fingerprint = input.settings.kernel.fingerprint
        if fingerprint != .automatic, settings.clientFingerprint, Self.needsFingerprint(mapping, settings: settings) {
            node["client-fingerprint"] = YAML.string(fingerprint.rawValue)
        }
        return node
    }

    // Match Core's proxyOption without changing the editor's string-based TLS settings.
    private static func needsFingerprint(_ mapping: Node.Mapping, settings: NodeSettings) -> Bool {
        func options(_ key: String) -> [Node] {
            if let exact = mapping[key] { return [exact] }
            return mapping.compactMap { field, value in
                field.string?.lowercased().replacingOccurrences(of: "_", with: "-") == key ? value : nil
            }
        }
        let fingerprints = options("client-fingerprint")
        if let value = fingerprints.first, fingerprints.count > 1 || value.tag != Tag(.null) { return false }
        if settings.builtInTLS { return true }
        let tls = options("tls")
        guard tls.count == 1, let value = tls.first else { return false }
        // Yams also resolves yes/on as booleans. Go YAML leaves them as strings.
        if value.tag == Tag(.bool) { return value.string?.lowercased() == "true" }
        guard value.tag == Tag(.int), let scalar = value.scalar else { return false }
        if let number = value.int { return number != 0 }
        return (UInt.construct(from: scalar) ?? 0) != 0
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
        if let runs = plan.compatible[id] {
            var repeated = [Node]()
            for (token, count, _) in runs {
                try Task.checkCancellation()
                let name = try names.resolve(token)
                remainingPoolBytes -= count * name.utf8.count
                guard remainingPoolBytes >= 0 else { throw invalid }
                repeated.append(contentsOf: repeatElement(YAML.string(name), count: count))
            }
            fields["proxies"] = YAML.list(repeated)
        } else if !members.isEmpty { fields["proxies"] = YAML.list(members.map(YAML.string)) }
        let native = nativeGroups.contains(id)
        var explicit = [String]()
        if plan.pools[id]?.isEmpty == false,
           native || source["filter"]?.string?.contains("\u{60}") == true || source["default-selected"]?.string?.isEmpty == false {
            explicit = try (plan.members[id] ?? []).map { token -> String in
                if token.hasPrefix("builtin:") { return String(token.dropFirst(8)) }
                guard let title = resources[token]?.values["name"] ?? groupDefinitions[token]?["name"]?.string ??
                    personalTitles[token] else { throw invalid }
                return title
            }
        }
        if native {
            var titles = Dictionary(uniqueKeysWithValues: zip(members, explicit.map(YAML.string)))
            for run in plan.compatible[id] ?? [] where run.hidden {
                let name = try names.resolve(run.id)
                if let title = resources[run.id]?.values["name"] ?? groupDefinitions[run.id]?["name"]?.string ?? personalTitles[run.id] {
                    titles[name] = YAML.string(title)
                }
            }
            if !titles.isEmpty { fields["wayline-titles"] = YAML.map(titles) }
            names.nativeGroups.insert(try names.resolve(id))
            for key in ["filter", "exclude-filter", "exclude-type"] { fields[key] = source[key] }
        }
        let extras = try groupPools(id, source: source, explicit: explicit, fields: &fields)
        // A provider may supply its own URL. Never send the user's private
        // manual test URL to a subscription's health checker.
        if (fields["url"]?.string ?? "").isEmpty && (type != "select" || (fields["interval"]?.int ?? 0) > 0),
           fields["use"] == nil {
            fields["url"] = YAML.string(KernelSettings.SpeedTest.defaultURL)
        }
        let original = resources[id].map { row in
            guard let uuid = UUID(uuidString: owner(id)), let doc = input.documents[uuid], doc.enabled else { return true }
            return doc.links.groups[exact: row.title]?.keepOriginal != false
        } ?? true
        // Imported groups inherit Mihomo’s empty-group behavior unless explicitly overridden.
        var fallback: String? = original && resources[id] != nil ? nil : "REJECT"
        if original, let target = source["empty-fallback"]?.string, !target.isEmpty {
            if ["DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE"].contains(target) { fallback = target }
            else if let token = local[owner(id)]?[Data(target.utf8)], !token.hasPrefix("group:"),
                    plan.dependencies[id]?.contains(token) == true {
                fallback = try names.resolve(token)
            } else {
                throw CompilationDiagnostic("unsafe_fallback", String(localized: "空组回退出口失效或可能造成意外直连。", table: "Runtime"), resource: id)
            }
        }
        var selection = plan.selections[id]
        var pinned = type == "select" && plan.pinnedGroups.contains(id)
        if pinned, let saved = selection, let range = saved.range(of: ":member:"),
           let digest = saved[range.upperBound...].split(separator: ":").first,
           Data(base64Encoded: String(digest))?.count == 32,
           let pool = pools[String(saved[..<range.lowerBound])],
           plan.pools[id]?.contains(String(saved[..<range.lowerBound])) == true,
           !pool.originals.contains(String(digest)) {
            names.removedChoices[String(id.dropFirst(6))] = saved
            // Restore the static part of the unpinned preview, including a
            // preferred explicit member after the first one. Pool defaults
            // still resolve against the expanded group below.
            if original, let preferred = source["default-selected"]?.string, !preferred.isEmpty {
                let hits = explicit.indices.filter { explicit[$0].utf8.elementsEqual(preferred.utf8) }
                selection = hits.count == 1 ? plan.members[id]?[hits[0]] : nil
            } else {
                selection = plan.members[id]?.first
            }
            pinned = false
        }
        let resolved = selection.flatMap { $0.hasPrefix("wl_pick_") ? $0 : names.forward[$0] }
        let available = resolved.map { name in native || members.contains(name) || extras.contains { $0.name == name } } ?? false
        if pinned && !available {
            guard preview || !plan.activeGroups.contains(id) else {
                throw CompilationDiagnostic("invalid_selection", String(localized: "代理集合的指定出口不可用，请在代理页重新选择。", table: "Runtime"), resource: id)
            }
            // No identity in this graph. Keep the original ID in SessionState
            // and explicitly leave the selector unbound until reselected.
            fields["wayline-selected"] = YAML.string("")
            if fields["use"] == nil && fields["proxies"] == nil { fields["proxies"] = YAML.list([YAML.string(fallback ?? "COMPATIBLE")]) }
        } else if native {
            if type == "select" {
                if original { fields["default-selected"] = source["default-selected"] }
                if pinned, let resolved { fields["wayline-selected"] = YAML.string(resolved) }
            }
        } else if members.isEmpty && extras.isEmpty {
            guard original, plan.pools[id]?.isEmpty == false else {
                throw CompilationDiagnostic("empty_group", String(localized: "策略组没有可用成员。", table: "Runtime"), resource: id)
            }
            if fields["use"] == nil && fields["proxies"] == nil { fields["proxies"] = YAML.list([YAML.string(fallback ?? "COMPATIBLE")]) }
            // EmptyFallback is not a selectable member. Mihomo supplies it when filtering leaves no candidates.
        } else if type == "select" {
            let preferred = original && !pinned ? source["default-selected"]?.string : nil
            let selected: String
            if selection != nil {
                // The static preview could only see the explicit candidates.
                if let preferred, !preferred.isEmpty, extras.contains(where: { $0.title.utf8.elementsEqual(preferred.utf8) }) {
                    throw CompilationDiagnostic("ambiguous_default", String(localized: "集合展开后默认成员重名，请明确选择成员。", table: "Runtime"), resource: id)
                }
                guard available, let resolved else { throw invalid }
                selected = resolved
            } else if let preferred, !preferred.isEmpty {
                let hits = extras.filter { $0.title.utf8.elementsEqual(preferred.utf8) }
                // A source default may disappear on refresh. Resolve only
                // after expansion and fall back to the first actual member.
                guard hits.count <= 1, !explicit.contains(where: { $0.utf8.elementsEqual(preferred.utf8) }),
                      let match = hits.first?.name ?? members.first ?? extras.first?.name else { throw invalid }
                selected = match
            } else if let first = members.first ?? extras.first?.name {
                selected = first
            } else { throw invalid }
            fields["default-selected"] = YAML.string(selected)
        }
        fields["empty-fallback"] = fallback.map(YAML.string)
        return YAML.map(fields)
    }
}
