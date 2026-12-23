import CryptoKit
import Foundation
import WaylineDomain

/// Presentation only. Never persist names in session state or expose endpoint credentials.
public struct ConfigurationCatalog: Identifiable, Sendable {
    /// Identifies this immutable in-memory projection, including labels and overrides.
    public let snapshotID = UUID()
    public let id: UUID
    public let label: String
    public let version: UUID
    let overrideDigest: Data?
    public let revision: Int
    public let savedLinks: ConfigurationLinks
    public let links: ConfigurationLinks
    public let nodes: [ProxyNode]
    private struct NodeIndex: Sendable {
        var ids = [String: Int]()
        var names = [String: Int]()

        init(_ nodes: [ProxyNode]) {
            for (i, node) in nodes.enumerated() {
                if ids[node.id] == nil { ids[node.id] = i }
                if names[node.name] == nil { names[node.name] = i }
            }
        }
    }
    private let nodeIndex: NodeIndex
    public func node(id: String) -> ProxyNode? { nodeIndex.ids[id].map { nodes[$0] } }
    public func node(named name: String) -> ProxyNode? { nodeIndex.names[name].map { nodes[$0] } }

    // Only the owner can use nodes with a dialer. Keep the UI's cross-source list independent.
    let ownedNodes: [ProxyNode]
    let dependencies: [String: [String]]
    let providerOrder: [String]
    public let ruleSets: [String:String]
    public let providers: [String:String]
    public let definitions: [SourceRow]
    public let eligible: Bool
    public let blocked: Bool
    public let local: Bool
    public let primary: String?
    public let defaultOutlet: String?
    public var key: String { id.uuidString }

    /// Matching only. These positions are local to the filtered list and cannot address YAML edits.
    public var personalEndpoints: [SourceRow] {
        nodes.enumerated().map { index, node in
            SourceRow(id: index, title: node.name, type: node.transport, detail: "",
                      values: ["name": node.name, "type": node.transport], yaml: "")
        }
    }

    public static func identity(_ doc: SourceDocument, _ row: SourceRow, _ kind: ResourceKind) -> String {
        let key = kind.rawValue + ":" + row.key(kind)
        let token = doc.links.identities[key]?.uuidString ?? Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        return doc.id.uuidString + ":" + token
    }

    public init(_ doc: SourceDocument, label: String) {
        id = doc.id
        version = doc.version
        overrideDigest = doc.overrideDigest
        revision = doc.revision
        self.label = label
        savedLinks = doc.links
        links = doc.enabled ? doc.links : ConfigurationLinks()
        local = doc.local
        blocked = doc.mergeBlocked || doc.damagedOverrides
        nodes = doc.personalEndpoints.map {
            ProxyNode(id: Self.identity(doc, $0, .nodes), name: $0.title, region: "", source: label, transport: $0.type)
        }
        nodeIndex = NodeIndex(nodes)
        ownedNodes = doc[.nodes].compactMap { row in
            guard row.title == row.key(.nodes), !doc.hidesName(row.title), !SourcePrivacy.sensitive(row.title) else { return nil }
            return ProxyNode(id: Self.identity(doc, row, .nodes), name: row.title, region: "", source: label, transport: row.type)
        }
        providerOrder = doc[.proxyProviders].map { Self.identity(doc, $0, .proxyProviders) }
        var edges = [String: [String]]()
        for kind in [ResourceKind.nodes, .groups] {
            for (index, uses) in doc.references[kind] ?? [:] where doc[kind].indices.contains(index) {
                let target = (kind == .groups ? "group:" : "") + Self.identity(doc, doc[kind][index], kind)
                for use in uses where !use.inactive {
                    guard let owner = use.owner, owner.isProvider || owner == .nodes,
                          let i = use.index, doc[owner].indices.contains(i) else { continue }
                    edges[Self.identity(doc, doc[owner][i], owner), default: []].append(target)
                }
            }
        }
        dependencies = edges
        ruleSets = Dictionary(doc[.ruleProviders].compactMap { row -> (String,String)? in
            guard row.title == row.key(.ruleProviders), !SourcePrivacy.sensitive(row.title) else { return nil }
            return (Self.identity(doc, row, .ruleProviders), row.title)
        }, uniquingKeysWith: { first, _ in first })
        providers = Dictionary(doc[.proxyProviders].compactMap { row -> (String,String)? in
            guard row.title == row.key(.proxyProviders), !SourcePrivacy.sensitive(row.title) else { return nil }
            return (Self.identity(doc, row, .proxyProviders), row.title)
        }, uniquingKeysWith: { first, _ in first })
        let allowed = Set(["name","proxies","use","filter","exclude-filter","exclude-type","include-all","include-all-proxies","include-all-providers","default-selected","empty-fallback"])
        definitions = doc[.groups].compactMap { row in
            guard row.title == row.key(.groups), !SourcePrivacy.sensitive(row.title), GroupSettings.types.contains(row.type) else { return nil }
            var fields = row.values.filter { allowed.contains($0.key) }
            for key in ["proxies", "use"] {
                if let value = fields[key] {
                    fields[key] = GroupSettings.list(value).map { doc.hidesName($0) ? "••••" : $0 }.joined(separator: "\n")
                }
            }
            for key in ["filter", "exclude-filter", "default-selected", "empty-fallback"] {
                if let value = fields[key], doc.hidesName(value) { fields[key] = "••••" }
            }
            fields["id"] = Self.identity(doc, row, .groups)
            return SourceRow(id: row.id, title: row.title, type: row.type, detail: "", values: fields, yaml: "")
        }
        let tail = doc[.rules].first { ["MATCH","FINAL"].contains($0.type) }?.ruleSummary?.target
        primary = definitions.first { $0.title == tail }?.values["id"]
        if let primary {
            defaultOutlet = "group:" + primary
        } else if let tail {
            defaultOutlet = nodes.first { $0.name == tail }?.id ?? links.ruleTargets[tail]
        } else { defaultOutlet = nil }
        eligible = !blocked && (!ownedNodes.isEmpty || !definitions.isEmpty || !providers.isEmpty || tail != nil)
    }

    public struct Preview: Sendable {
        let source: UUID
        let version: UUID
        let revision: Int
        let digest: Data?
        public let groups: [ProxyGroup]
        public let issues: [String]
        let pools: [String: [String]]
        let unverified: Set<String>
        let invalid: Set<String>
    }

    public func preview(in catalog: [ConfigurationCatalog], personal: PersonalCatalog?) -> Preview {
        var pools = [String: [String]]()
        var unverified = Set<String>()
        var invalid = Set<String>()
        guard !blocked else { return Preview(source: id, version: version, revision: revision, digest: overrideDigest, groups: [], issues: [String(localized: "配置存在错误，请先修复。", table: "Subscriptions")], pools: [:], unverified: [], invalid: []) }
        var issues = [String]()
        var output = [ProxyGroup]()
        let available = catalog.filter { !$0.blocked }
        var choices = available.flatMap(\.nodes).map(ProxyMember.node)
        if let personal {
            choices += (personal.servers + personal.chains).filter { !personal.unresolved.contains($0.id) }.map(ProxyMember.node)
            choices += personal.groups.map { .group(id: $0.id, name: $0.name) }
        }
        let members = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { a,_ in a })
        for (name, token) in links.ruleTargets where members[token] == nil {
            issues.append(String(localized: "规则出口「\(name)」已失效。", table: "Subscriptions"))
        }
        for (name, token) in links.ruleSets where !available.contains(where: { $0.ruleSets[token] != nil }) {
            issues.append(String(localized: "规则集「\(name)」已失效。", table: "Subscriptions"))
        }
        var own = Dictionary(ownedNodes.map { ($0.name, ProxyMember.node($0)) }, uniquingKeysWith: { a,_ in a })
        own["DIRECT"] = .direct
        own["REJECT"] = .reject
        for row in definitions { own[row.title] = .group(id: row.values["id"]!, name: row.title) }
        func append(_ name: String, _ id: String, _ mode: ProxyGroup.Mode, _ list: [ProxyMember], _ preferred: String?,
                    pending: Bool = false, invalid: Bool = false, additions: [String] = []) {
            var seen = Set<String>()
            let unique = list.filter { seen.insert($0.id).inserted }
            let selected: String?
            if let preferred, !preferred.isEmpty {
                let hits = unique.filter { $0.name == preferred || $0.id == "builtin:" + preferred }
                selected = hits.isEmpty && !pending ? unique.first?.id : (hits.count == 1 ? hits.first?.id : nil)
            } else { selected = unique.first?.id }
            output.append(.init(id: id, name: name, mode: mode, members: unique,
                                currentID: mode == .select && !invalid ? selected : nil,
                                pendingProviders: pending, addedIDs: seen.intersection(additions)))
        }
        if definitions.isEmpty && (!ownedNodes.isEmpty || !providers.isEmpty) {
            append(String(localized: "节点选择", table: "Subscriptions"), key + ":auto", .select, ownedNodes.map(ProxyMember.node), nil, pending: !providers.isEmpty)
            pools[key + ":auto"] = providerOrder
            if !providers.isEmpty { issues.append(String(localized: "静态预览未加载代理集合。", table: "Subscriptions")) }
        }
        for row in definitions {
            let name = row.title
            var fields = row.values
            let options = links.groups[name] ?? MemberSettings(type: row.type)
            guard options.type == row.type else { issues.append(name + String(localized: " 类型已变更，请重设成员。", table: "Subscriptions")); continue }
            var list = [ProxyMember]()
            var invalidPin = false
            if options.keepOriginal {
                for item in GroupSettings.list(fields["proxies"]) where !options.removed.contains(item) {
                    if let member = own[item] { list.append(member) }
                    else { invalidPin = true; issues.append(name + String(localized: " 有不可预览的成员。", table: "Subscriptions")) }
                }
            }
            let excludedIDs = Set(options.removed.compactMap { own[$0]?.id })
            var unsupportedFilter = false
            for id in options.additions {
                if id == ProxyMember.direct.id { list.append(.direct) }
                else if id == ProxyMember.reject.id { list.append(.reject) }
                else if let member = members[id] { list.append(member) }
                else { invalidPin = true; issues.append(name + String(localized: " 的指定成员失效。", table: "Subscriptions")) }
            }
            let scope = options.keepOriginal ? (options.followDefaults ? links.defaults : options.custom) : nil
            if let scope, !scope.owners.isSubset(of: Set(available.map(\.id))) {
                invalidPin = true
                issues.append(name + String(localized: " 的节点来源失效。", table: "Subscriptions"))
            }
            if let scope {
                for (owner, ids) in scope.providers where !ids.isEmpty {
                    if let source = available.first(where: { $0.id == owner }), !ids.isSubset(of: Set(source.providers.keys)) {
                        invalidPin = true
                        issues.append(name + String(localized: " 的代理集合失效。", table: "Subscriptions"))
                    }
                }
            }
            let sources = scope?.nodes ?? (options.keepOriginal && GroupSettings.includes("include-all-proxies", fields) ? [id] : [])
            if invalidPin { invalid.insert(fields["id"]!) }
            fields["include-all-proxies"] = "true"
            list = list.filter { member in
                let title = member.id.hasPrefix("builtin:") ? String(member.id.dropFirst(8)) : member.name
                let candidate = SourceRow(id: 0, title: title, type: member.node?.transport ?? member.kind, detail: "", values: ["name":title], yaml: "")
                var explicit = fields
                explicit["filter"] = ""
                guard let included = GroupSettings.inclusion(of: candidate, in: explicit) else {
                    unsupportedFilter = true
                    invalidPin = true
                    return false
                }
                if !included && options.additions.contains(member.id) {
                    invalid.insert(fields["id"]!)
                    issues.append(name + String(localized: " 的指定成员被排除条件过滤。", table: "Subscriptions"))
                }
                return included
            }
            let groupID = fields["id"]!
            if unsupportedFilter {
                unverified.insert(groupID)
                issues.append(name + String(localized: " 的排除条件需要内核核验。", table: "Subscriptions"))
            }
            for source in available where sources.contains(source.id) {
                let candidates = source.id == id && scope == nil ? ownedNodes : source.nodes
                for node in candidates.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                    if excludedIDs.contains(node.id) { continue }
                    let candidate = SourceRow(id: 0, title: node.name, type: node.transport, detail: "", values: ["name":node.name], yaml: "")
                    guard let match = GroupSettings.inclusion(of: candidate, in: fields) else {
                        invalidPin = true
                        unverified.insert(groupID)
                        issues.append(name + String(localized: " 的复杂筛选需要内核核验。", table: "Subscriptions"))
                        break
                    }
                    if match { list.append(.node(node)) }
                }
            }
            if let scope {
                pools[groupID] = available.flatMap { source in
                    source.providerOrder.filter { scope.providers[source.id]?.contains($0) == true }
                }
            } else if options.keepOriginal {
                if GroupSettings.includes("include-all-providers", fields) {
                    pools[groupID] = providerOrder
                } else {
                    let names = GroupSettings.list(fields["use"])
                    let mapped = names.compactMap { name in providers.first { $0.value == name }?.key }
                    if mapped.count != names.count { invalid.insert(groupID) }
                    pools[groupID] = mapped
                }
            }
            if let ordered = GroupSettings.ordered(list, by: fields["filter"] ?? "", name: { $0.name }) {
                list = ordered
            } else { unverified.insert(groupID) }
            let pending = pools[groupID]?.isEmpty == false
            if !pending && list.isEmpty && !invalidPin && scope == nil && options.keepOriginal,
               GroupSettings.includes("include-all-proxies", row.values) {
                let fallback = fields["empty-fallback"] ?? "REJECT"
                if let member = own[fallback] { list.append(member) }
            }
            if !pending && list.isEmpty { issues.append(name + String(localized: " 暂无可用成员。", table: "Subscriptions")) }
            append(name, fields["id"]!, ProxyGroup.Mode(rawValue: GroupSettings.labels[row.type]!)!, list,
                   options.keepOriginal ? fields["default-selected"] : nil, pending: pending, invalid: invalidPin, additions: options.additions)
        }
        if !Set(links.groups.keys).isSubset(of: Set(definitions.map(\.title))) { issues.append(String(localized: "存在已失效的策略组调整。", table: "Subscriptions")) }
        return Preview(source: id, version: version, revision: revision, digest: overrideDigest, groups: output, issues: issues, pools: pools, unverified: unverified, invalid: invalid)
    }
}

extension ConfigurationCatalog {
    /// Only aliases actually selected by the user are committed with the rule.
    public static func ruleOptions(_ doc: SourceDocument, sources: [Self], personal: PersonalCatalog?) -> ConfigurationLinks {
        var result = doc.links
        var taken = Set((doc[.nodes] + doc[.groups] + doc[.ruleProviders]).map(\.title))
        taken.formUnion(result.ruleTargets.keys)
        taken.formUnion(result.ruleSets.keys)
        func insert(_ name: String, _ id: String, into table: inout [String:String]) {
            guard !name.contains(","), !SourcePrivacy.sensitive(name), table[name] != id else { return }
            // Preserve an obsolete alias for diagnosis but offer its new namesake for explicit rebinding.
            var alias = name
            var suffix = 2
            while taken.contains(alias) {
                if table[alias] == id { return }
                alias = name + " · " + String(suffix)
                suffix += 1
            }
            taken.insert(alias)
            table[alias] = id
        }
        for source in sources where !source.blocked && source.id != doc.id {
            for node in source.nodes { insert(source.label + " / " + node.name, node.id, into: &result.ruleTargets) }
            for (id, name) in source.ruleSets { insert(source.label + " / " + name, id, into: &result.ruleSets) }
        }
        if let personal {
            for node in personal.servers + personal.chains where !personal.unresolved.contains(node.id) {
                insert(String(localized: "我的代理") + " / " + node.name, node.id, into: &result.ruleTargets)
            }
            for group in personal.groups { insert(String(localized: "我的代理") + " / " + group.name, "group:" + group.id, into: &result.ruleTargets) }
        }
        return result
    }
}

extension NodeScope {
    public func available(in sources: [ConfigurationCatalog]) -> Self {
        var valid = NodeScope()
        for source in sources where !source.blocked {
            if nodes.contains(source.id), !source.nodes.isEmpty { valid.nodes.insert(source.id) }
            if let ids = providers[source.id] {
                let found = ids.intersection(source.providers.keys)
                if !found.isEmpty { valid.providers[source.id] = found }
            }
        }
        return valid
    }
}

extension ConfigurationCatalog {
    // Check explicit pins once per catalog refresh. Provider contents are unknown until the core loads them.
    public static func referenceIssues(in sources: [Self], personal: PersonalCatalog?) -> [UUID: String] {
        let available = sources.filter { !$0.blocked }
        var targets = Set(available.flatMap { $0.nodes.map(\.id) })
        let sets = Set(available.flatMap { $0.ruleSets.keys })
        let providers = Set(available.flatMap { $0.providers.keys })
        let owners = Set(available.map(\.id))
        if let personal {
            targets.formUnion((personal.servers + personal.chains).map(\.id).filter { !personal.unresolved.contains($0) })
            targets.formUnion(personal.groups.map { "group:" + $0.id })
        }
        targets.formUnion([ProxyMember.direct.id, ProxyMember.reject.id])
        var issues = [UUID: String]()
        for source in available {
            let links = source.links
            if !sets.isSuperset(of: links.ruleSets.values) {
                issues[source.id] = String(localized: "规则集引用失效，请在规则中重新选择。", table: "Subscriptions")
            } else if !targets.isSuperset(of: links.ruleTargets.values) {
                issues[source.id] = String(localized: "规则出口失效，请在规则中重新选择。", table: "Subscriptions")
            } else {
                for row in source.definitions {
                    guard let options = links.groups[row.title] else { continue }
                    if options.type != row.type {
                        issues[source.id] = row.title + String(localized: " 类型已变更，请重设成员。", table: "Subscriptions")
                        break
                    }
                    if !targets.isSuperset(of: options.additions) {
                        issues[source.id] = row.title + String(localized: " 的指定成员失效，请重新选择。", table: "Subscriptions")
                        break
                    }
                    if options.keepOriginal, let scope = options.followDefaults ? links.defaults : options.custom,
                       !owners.isSuperset(of: scope.owners) || scope.providers.values.contains(where: { !providers.isSuperset(of: $0) }) {
                        issues[source.id] = row.title + String(localized: " 的节点来源或代理集合失效，请重新选择。", table: "Subscriptions")
                        break
                    }
                }
            }
        }
        return issues
    }
}

extension ConfigurationCatalog {
    // Only the fields used by the menu and cross-configuration checks. Never serialize a SourceDocument.
    package struct Index: Codable {
        struct Group: Codable {
            let id: Int
            let title, type: String
            let fields: [String: String]
        }
        let overrideDigest: Data?
        let savedLinks: ConfigurationLinks
        let enabled: Bool
        let nodes, ownedNodes: [ProxyNode]
        let dependencies: [String: [String]]
        let providerOrder: [String]
        let ruleSets, providers: [String: String]
        let groups: [Group]
        let eligible, blocked, local: Bool
        let primary, defaultOutlet: String?
    }

    package var index: Index {
        Index(overrideDigest: overrideDigest, savedLinks: savedLinks, enabled: links == savedLinks, nodes: nodes,
              ownedNodes: ownedNodes, dependencies: dependencies, providerOrder: providerOrder,
              ruleSets: ruleSets, providers: providers,
              groups: definitions.map { .init(id: $0.id, title: $0.title, type: $0.type, fields: $0.values) },
              eligible: eligible, blocked: blocked, local: local, primary: primary, defaultOutlet: defaultOutlet)
    }

    package init(index: Index, id: UUID, version: UUID, label: String, revision: Int) {
        self.id = id
        self.version = version
        self.label = label
        self.revision = revision
        overrideDigest = index.overrideDigest
        savedLinks = index.savedLinks
        links = index.enabled ? savedLinks : ConfigurationLinks()
        nodes = index.nodes
        nodeIndex = NodeIndex(nodes)
        ownedNodes = index.ownedNodes
        dependencies = index.dependencies
        providerOrder = index.providerOrder
        ruleSets = index.ruleSets
        providers = index.providers
        definitions = index.groups.map {
            SourceRow(id: $0.id, title: $0.title, type: $0.type, detail: "", values: $0.fields, yaml: "")
        }
        eligible = index.eligible
        blocked = index.blocked
        local = index.local
        primary = index.primary
        defaultOutlet = index.defaultOutlet
    }
}
