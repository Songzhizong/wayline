import Foundation
import WaylineDomain
import WaylineApplication

extension ArchivedSource {
    func backupDocument() throws -> SourceDocument? {
        guard let cache, let version = item.cacheID else {
            if item.isLocal { throw SourceIssue.stale }
            return nil
        }
        let contents = try LocalContent.read(cache, local: item.isLocal)
        let raw = try SourceYAML.document(String(decoding: contents.yaml, as: UTF8.self),
                                          id: item.id, version: version, bindings: contents.links)
        guard let overrides else { return raw }
        return try JSONDecoder().decode(SourceOverrides.self, from: overrides).merge(raw)
    }

    static func filePaths(_ document: SourceDocument) throws -> Set<String> {
        var paths = Set<String>()
        for kind in [ResourceKind.proxyProviders, .ruleProviders] {
            for row in document[kind] where row.type == "file" {
                guard let raw = try SourceYAML.parse(row.yaml)[row.key(kind)]?["path"]?.string,
                      let path = RuleProviderSettings.normalizedPath(raw) else { throw SourceIssue.stale }
                paths.insert(path)
            }
        }
        return paths
    }
}

extension SettingsArchive {
    func validateResources() throws {
        guard let personal else { return }
        let ids = Set(sources.map(\.item.id))
        var nodes = [UUID: Set<Data>]()
        for source in sources {
            guard let document = try source.backupDocument() else {
                guard source.providers == nil else { throw SourceIssue.stale }
                continue
            }
            let paths = try ArchivedSource.filePaths(document)
            guard Set((source.providers ?? [:]).keys) == paths,
                  document.links.dependencies.isSubset(of: ids) else { throw SourceIssue.stale }
            nodes[source.item.id] = Set(document.personalEndpoints.map { Data($0.title.utf8) })
        }
        func check(_ id: UUID, _ name: String) throws {
            guard nodes[id]?.contains(Data(name.utf8)) == true else { throw SourceIssue.stale }
        }
        for link in personal.links { try check(link.source, link.original) }
        for node in personal.groupNodes { try check(node.source, node.original) }
        for hop in personal.chains.flatMap(\.hops) {
            if let owner = hop.sourceID, !ids.contains(owner) { throw SourceIssue.stale }
            if case .node(let id, let name) = hop { try check(id, name) }
        }
        for rule in personal.rules.exitOwners {
            if case .configurationGroup(let id, _) = rule.exit, !ids.contains(id) { throw SourceIssue.stale }
            if case .node(let id, let name) = rule.exit { try check(id, name) }
        }
        for group in personal.groups {
            guard Set(group.memberSources ?? []).isSubset(of: ids) else { throw SourceIssue.stale }
        }
    }
}

extension PersonalLibrary {
    func addingMissing(_ incoming: Self) throws -> Self {
        func combine<T: Identifiable>(_ local: [T], _ other: [T]) -> [T] {
            let ids = Set(local.map(\.id))
            return local + other.filter { !ids.contains($0.id) }
        }
        var value = self
        value.servers = combine(servers, incoming.servers)
        value.links = combine(links, incoming.links)
        value.chains = combine(chains, incoming.chains)
        value.groups = combine(groups, incoming.groups)
        if value.servers.count != servers.count || value.links.count != links.count ||
            value.chains.count != chains.count || value.groups.count != groups.count {
            value.revision = UUID()
        }
        if isInitialRuleSet { return try value.attaching(incoming.ruleSet) }
        // Local identity wins even if a rule has moved between groups since export.
        let existing = Set(rules.map(\.id) + rules.resolvedRules.map(\.id))
        var combined = rules
        for row in incoming.rules where !row.supportsQuickBlock {
            if row.isGroup {
                let missing = row.members.filter { !existing.contains($0.id) }
                if let i = combined.firstIndex(where: { $0.id == row.id && $0.isGroup }) {
                    combined[i].members += missing
                } else if !existing.contains(row.id) {
                    var group = row
                    group.members = missing
                    combined.append(group)
                }
            } else if !existing.contains(row.id) {
                combined.append(row)
            }
        }
        return combined == rules ? value : try value.replacingRules(combined)
    }
}
