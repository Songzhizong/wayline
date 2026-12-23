import Foundation
import WaylineDomain

/// Editable, explicit members only. Dynamic sources are evaluated separately by ConfigurationCatalog.
public struct GroupMembership: Sendable {
    public enum Source: Hashable, Sendable {
        case configuration(UUID), personal, groups, builtins
    }

    public struct Section: Identifiable, Sendable {
        public let id: Source
        public let label: String
        public let members: [ProxyMember]
    }

    public let originals: [String]
    public let sections: [Section]
    public let byID: [String: ProxyMember]
    public let dynamic: Bool
    public let excluded: Set<String>
    public let selected: Set<String>
    public let count: Int
    private let originalNames: [String: String]

    public init(document: SourceDocument, group: SourceRow, options: MemberSettings,
                catalogs: [ConfigurationCatalog], personal: PersonalCatalog?) {
        var seen = Set<String>()
        let names = options.keepOriginal ? GroupSettings.list(group.values["proxies"]).filter { seen.insert($0).inserted } : []
        originals = names
        excluded = options.removed.intersection(seen)
        let scope = options.followDefaults ? document.links.defaults : options.custom
        dynamic = options.keepOriginal && (scope.map { !$0.owners.isEmpty } ?? GroupSettings.dynamic(group.values))

        var all = catalogs.filter { !$0.blocked && !$0.nodes.isEmpty }.map {
            Section(id: .configuration($0.id), label: $0.label, members: $0.nodes.map(ProxyMember.node))
        }
        if let personal {
            let nodes = (personal.servers + personal.chains).filter { !personal.unresolved.contains($0.id) }
            if !nodes.isEmpty {
                all.append(Section(id: .personal, label: String(localized: "我的代理"), members: nodes.map(ProxyMember.node)))
            }
            if group.type == "select", !personal.groups.isEmpty {
                all.append(Section(id: .groups, label: String(localized: "个人策略组"), members: personal.groups.map { .group(id: $0.id, name: $0.name) }))
            }
        }
        if group.type == "select" {
            all.append(Section(id: .builtins, label: String(localized: "内置出口"), members: [.direct, .reject]))
        }
        byID = Dictionary(all.flatMap(\.members).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Previously saved local references must remain resolvable even when hidden from the picker.
        sections = all.filter { !options.keepOriginal || $0.id != .configuration(document.id) }
        var aliases = [ProxyMember.direct.id: "DIRECT", ProxyMember.reject.id: "REJECT"]
        if let own = catalogs.first(where: { $0.id == document.id }) {
            for node in own.nodes { aliases[node.id] = node.name }
        }
        originalNames = aliases.filter { seen.contains($0.value) }
        let retained = seen.subtracting(excluded)
        let mapped = originalNames.filter { retained.contains($0.value) }.keys
        selected = Set(options.additions).union(mapped)
        count = retained.count + Set(options.additions).subtracting(mapped).count
    }

    public func add(_ id: String, to options: inout MemberSettings) {
        guard byID[id] != nil, !options.additions.contains(id) else { return }
        if let name = originalNames[id] { options.removed.remove(name) }
        else { options.additions.append(id) }
    }

    public func setExcluded(_ exclude: Bool, names: [String], in options: inout MemberSettings) {
        let targets = Set(names).intersection(originals)
        if exclude { options.removed.formUnion(targets) }
        else { options.removed.subtract(targets) }
        // An old explicit pin for the same outlet must not override this edit.
        options.additions.removeAll { id in originalNames[id].map(targets.contains) ?? false }
    }
}
