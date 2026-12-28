import Foundation
import WaylineDomain

extension PersonalLibrary {
    // Inspect saved definitions, including disabled rules and nodes that no longer resolve.
    public func references(to source: UUID, document: SourceDocument?) -> [SubscriptionImpact.Step] {
        var rows = [SubscriptionImpact.Step]()
        for rule in rules {
            switch rule.exit {
            case .node(let owner, _), .configurationGroup(let owner, _):
                if owner == source {
                    rows.append(.init("rule:" + rule.id.uuidString, rule.name,
                                      kind: rule.isGroup ? .ruleGroup : .rule, owner: rule.id))
                }
            default: continue
            }
        }
        for chain in chains where chain.hops.contains(where: {
            if case .node(let owner, _) = $0 { return owner == source }
            return false
        }) {
            rows.append(.init(Self.key(chain.id), chain.name, kind: .chain, owner: chain.id))
        }
        for link in links where link.source == source {
            rows.append(.init(Self.key(link.id), link.name, kind: .link, owner: link.id))
        }
        let definitions = document?[.groups] ?? []
        for (index, group) in groups.enumerated() where group.memberSources?.contains(source) == true ||
            group.memberNodes?.contains(where: { $0.source == source }) == true {
            let title = definitions.indices.contains(index) ? definitions[index].title : ""
            rows.append(.init("group:" + Self.key(group.id), title, kind: .group, owner: group.id))
        }
        return rows
    }
}

extension SubscriptionImpactContext {
    public func removalReferences(to source: UUID) -> [SubscriptionImpact.Step] {
        var rows = library.references(to: source, document: document)
        for other in sources where other.id != source && other.savedLinks.dependencies.contains(source) {
            let links = other.savedLinks
            var remaining = links
            for group in other.definitions {
                guard let key = group.values["id"], let settings = links.groups[exact: group.title] else { continue }
                var binding = ConfigurationLinks()
                binding.groups[group.title] = settings
                guard binding.dependencies.contains(source) else { continue }
                remaining.groups[group.title] = nil
                rows.append(.init("group:" + key, other.label + " · " + group.title, kind: .membership, owner: other.id))
            }
            if remaining.dependencies.contains(source) {
                rows.append(.init("source:" + other.key, other.label, kind: .source, owner: other.id))
            }
        }
        let prefix = source.uuidString + ":"
        for (key, pin) in (state.globalExits ?? [:]).sorted(by: { $0.key < $1.key }) where pin.hasPrefix(prefix) {
            let label = sources.first { $0.key == key }?.label ?? ""
            rows.append(.init("global:" + key + ":" + pin, label, kind: .global, owner: UUID(uuidString: key)))
        }
        let saved = favorites.filter { $0.hasPrefix(prefix) }
        if !saved.isEmpty {
            var missing = saved
            if let catalog = sources.first(where: { $0.id == source }) {
                for node in catalog.ownedNodes where missing.remove(node.id) != nil {
                    rows.append(.init("favorite:" + node.id, node.name, kind: .favorite))
                }
            }
            for token in missing.sorted() {
                rows.append(.init("favorite:" + token, "", kind: .favorite))
            }
        }
        return rows
    }
}
