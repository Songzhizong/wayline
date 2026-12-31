import Foundation
import CryptoKit
import WaylineDomain

extension SourceDocument {
    /// Keep credentials out of cross-source UI snapshots, even when names share YAML anchors.
    public var personalEndpoints: [SourceRow] {
        guard !mergeBlocked, !damagedOverrides else { return [] }
        return self[.nodes].compactMap { row in
            guard row.title == row.key(.nodes), !hidesName(row.title), !SourcePrivacy.sensitive(row.title),
                  GroupSettings.validName(row.title), row.values["dialer-proxy", default: ""].isEmpty else { return nil }
            return SourceRow(id: row.id, title: row.title, type: row.type, detail: "",
                             values: ["name": row.title, "type": row.type], yaml: "")
        }
    }
}

/// A display projection. Credentials and endpoints never enter the proxy engine or menu.
public struct PersonalCatalog: Sendable {
    public let servers: [ProxyNode]
    public let chains: [ProxyNode]
    public let groups: [ProxyGroup]
    /// External nodes can change without an edit to the library.
    public let snapshotID = UUID()
    public let revision: UUID
    public let missing: Set<UUID>
    public let unresolved: Set<String>
    private let chainNodes: [PersonalLibrary.Hop: ProxyNode]
    public func endpoint(_ hop: PersonalLibrary.Hop) -> ProxyNode? {
        if case .personal(let id) = hop { return byID[id] }
        return chainNodes[hop]
    }

    public let byID: [UUID: ProxyNode]
    // Map fixed and dynamic subscription members back to their owner, without persisting display names.
    public let dynamicOwners: [String: UUID]
    public let invalidGroups: Set<String>
    let unverifiedGroups: Set<String>

    public init(_ value: PersonalLibrary, document: SourceDocument, sources: [UUID:String] = [:],
                external: [UUID:[SourceRow]] = [:], externalGroups: [String:String]? = nil, unavailable: Set<UUID> = []) {
        revision = value.revision
        let linkIndex = Dictionary(uniqueKeysWithValues: value.links.map { ($0.id, $0) })
        let indexed = external.mapValues { Dictionary($0.map { ($0.title, $0) }, uniquingKeysWith: { first, _ in first }) }
        var invalid = unavailable
        var resolved = [String:SourceRow]()
        for link in value.links {
            if let definition = indexed[link.source]?[exact: link.original] {
                resolved[link.name] = SourceRow(id: definition.id, title: link.name, type: definition.type, detail: "",
                    values: ["name": link.name, "type": definition.type], yaml: "")
            } else { invalid.insert(link.id) }
        }
        let groupNames = Dictionary(uniqueKeysWithValues: zip(value.groups, document[.groups]).map {
            (PersonalLibrary.key($0.id), $1.title)
        })
        var direct = [PersonalLibrary.Hop: ProxyNode]()
        for chain in value.chains {
            var missingHops = Set<PersonalLibrary.Hop>()
            for hop in chain.hops {
                switch hop {
                case .group(let id):
                    let title = groupNames[id] ?? externalGroups?[id]
                    if title == nil && externalGroups != nil { missingHops.insert(hop) }
                    direct[hop] = ProxyNode(id: "group:" + id, name: title ?? "策略组", region: "",
                        source: hop.sourceID.flatMap { sources[$0] } ?? "我的代理", transport: "策略组")
                case .personal(let id):
                    if invalid.contains(id) { missingHops.insert(hop) }
                case .node(let id, let name):
                    let row = indexed[id]?[exact: name]
                    if row == nil { missingHops.insert(hop) }
                    direct[hop] = ProxyNode(id: id.uuidString + ":" + name, name: name, region: "",
                        source: row == nil ? "引用失效" : sources[id] ?? "配置", transport: row?.type.uppercased() ?? "引用")
                }
            }
            if missingHops.contains(chain.exit) || chain.relays.allSatisfy(missingHops.contains) {
                invalid.insert(chain.id)
            }
        }
        chainNodes = direct
        missing = invalid
        let invalidKeys = Set(invalid.map(PersonalLibrary.key))
        unresolved = invalidKeys
        var endpoints = [ProxyNode]()
        var paths = [ProxyNode]()
        var lookup = [UUID:ProxyNode]()
        let ids = value.outlets
        for (i, row) in document[.nodes].enumerated() where ids.indices.contains(i) {
            let link = linkIndex[ids[i]]
            let path = i >= value.servers.count + value.links.count
            let node = ProxyNode(id: PersonalLibrary.key(ids[i]), name: row.title, region: "",
                source: invalid.contains(ids[i]) ? "引用失效" : link.map { sources[$0.source] ?? "来源缺失" } ?? (path ? "代理链" : "我的代理"),
                transport: path ? "代理链" : link == nil ? row.type.uppercased() : resolved[row.title]?.type.uppercased() ?? "引用")
            if path { paths.append(node) } else { endpoints.append(node) }
            lookup[ids[i]] = node
        }
        servers = endpoints
        chains = paths
        byID = lookup
        let nodes = Dictionary((endpoints + paths).filter { !invalidKeys.contains($0.id) }.map { ($0.name, $0) }, uniquingKeysWith: { a,_ in a })
        let definitions = Dictionary(document[.nodes].map { ($0.title, $0) }, uniquingKeysWith: { a,_ in a })
        let aliases = Dictionary(uniqueKeysWithValues: value.links.map { ($0.name, $0) })
        var owners = [String: UUID]()
        var invalidGroups = Set<String>()
        var unverified = Set<String>()
        let nested = Dictionary(uniqueKeysWithValues: zip(document[.groups], value.groups).map {
            ($0.title, (PersonalLibrary.key($1.id), ProxyGroup.Mode(mihomoType: $0.type)?.adapterType))
        })
        groups = zip(document[.groups], value.groups).map { row, entry in
            let fields = row.values
            let mode = ProxyGroup.Mode(mihomoType: row.type) ?? .select
            let scope = entry.memberSources ?? []
            let groupKey = PersonalLibrary.key(entry.id)
            if scope.contains(where: { external[$0] == nil }) { invalidGroups.insert(groupKey) }
            let dynamic = GroupSettings.includes("include-all-proxies", fields)
            let dynamicFilter = GroupSettings.nodeFilter(fields)
            func included(_ node: SourceRow) -> Bool {
                guard dynamic else { return false }
                guard let result = dynamicFilter(node.title, node.type) else {
                    unverified.insert(groupKey)
                    return false
                }
                return result
            }
            let fixed = Dictionary((entry.memberNodes ?? []).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            func externalMember(_ id: UUID, _ item: SourceRow) -> ProxyMember {
                let hash = Data(SHA256.hash(data: Data((id.uuidString + item.title).utf8))).base64EncodedString()
                let key = "personal:external:" + hash
                owners[key] = id
                return .node(ProxyNode(id: key, name: item.title, region: "",
                                       source: sources[id] ?? "配置", transport: item.type.uppercased()))
            }
            var selectedID: String?
            var seen = Set<Data>()
            var used = [UUID:Set<String>]()
            var explicit = fields
            explicit["filter"] = ""
            let explicitFilter = GroupSettings.Filter(explicit)
            let names = GroupSettings.list(fields["proxies"])
            var members = names.compactMap { name -> ProxyMember? in
                guard seen.insert(Data(name.utf8)).inserted else { return nil }
                let member: ProxyMember
                let type: String
                if name == "DIRECT" || name == "REJECT" {
                    member = name == "DIRECT" ? .direct : .reject
                    type = name
                } else if let ref = fixed[exact: name], let item = indexed[ref.source]?[exact: ref.original] {
                    member = externalMember(ref.source, item)
                    type = item.type
                } else if let (child, adapter) = nested[exact: name], let adapter {
                    member = .group(id: child, name: name)
                    type = adapter
                } else if let node = nodes[exact: name], let definition = resolved[name] ?? definitions[name] {
                    member = .node(node)
                    type = definition.type
                } else {
                    invalidGroups.insert(groupKey)
                    return nil
                }
                guard let accepted = explicitFilter.accepts(fixed[name]?.original ?? name, type: type, group: true) else {
                    unverified.insert(groupKey)
                    return nil
                }
                guard accepted else { return nil }
                if let ref = fixed[name] {
                    used[ref.source, default: []].insert(ref.original)
                    if fields["default-selected"] == name { selectedID = member.id }
                }
                if let link = aliases[name] { used[link.source, default: []].insert(link.original) }
                return member
            }
            if scope.isEmpty {
                for item in document[.nodes] where included(resolved[item.title] ?? item) {
                    if let link = aliases[item.title], used[link.source]?.contains(link.original) == true { continue }
                    if let node = nodes[item.title], seen.insert(Data(item.title.utf8)).inserted { members.append(.node(node)) }
                }
            } else {
                var unique = Set<String>()
                for id in scope {
                    for item in external[id] ?? [] where included(item) {
                        guard used[id]?.contains(item.title) != true else { continue }
                        let member = externalMember(id, item)
                        if unique.insert(member.id).inserted { members.append(member) }
                    }
                }
            }
            let matches = members.filter { $0.configurationName.utf8.elementsEqual(fields["default-selected", default: ""].utf8) }
            // An explicitly configured default may disappear or become ambiguous after refresh.
            let choice = fields["default-selected", default: ""].isEmpty ? members.first :
                (matches.count == 1 ? matches.first : nil)
            return ProxyGroup(id: PersonalLibrary.key(entry.id), name: row.title, mode: mode, members: members,
                              currentID: mode == .select ? (selectedID ?? choice?.id) : nil)
        }
        dynamicOwners = owners
        self.invalidGroups = invalidGroups
        unverifiedGroups = unverified
    }
}
