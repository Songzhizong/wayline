import Foundation
import WaylineDomain

/// The same integer can identify a suspended row in several resource categories.
public struct LegacyResource: Identifiable, Sendable {
    public let kind: ResourceKind
    public let row: SourceRow
    public var id: String { kind.rawValue + ":" + String(row.id) }

    public init(_ kind: ResourceKind, _ row: SourceRow) {
        self.kind = kind
        self.row = row
    }

    public func original(in document: SourceDocument) -> LegacyResource? {
        var candidates = kind.namespace
        // A group may generate an implicit proxy provider with the same name.
        if kind == .groups { candidates.append(.proxyProviders) }
        if kind == .proxyProviders { candidates.append(.groups) }
        for other in candidates {
            if let match = (document[other] + (document.removed[other] ?? [])).first(where: {
                !$0.origin.custom && $0.key(other).utf8.elementsEqual(row.key(kind).utf8)
            }) { return LegacyResource(other, match) }
        }
        return nil
    }

    public func rename(to name: String) -> SourceChange {
        .fields(kind, row.id, [kind.isProvider ? "provider" : "name": name])
    }
}

/// A saved association belongs to a specific editable group, rule or default scope.
/// Labels come from the current catalogs. Never present internal binding tokens.
public struct LegacyAssociation: Sendable {
    public enum Role: Sendable {
        case nodes, provider, member, exit, ruleSet, missingGroup, groupType
    }
    public let owner: LegacyResource?
    public let role: Role
    public let name: String?
    public let source: String?
    public let valid: Bool
    public let missingGroup: String?

    public static func list(_ document: SourceDocument, sources: [ConfigurationCatalog],
                            personal: PersonalCatalog?) async -> [Self] {
        let links = document.links
        var rows = [Self]()
        let catalogs = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let mine = String(localized: "我的代理")
        var personalNames = [String: String]()
        if let personal {
            for node in personal.servers + personal.chains { personalNames[node.id] = node.name }
            for group in personal.groups { personalNames["group:" + group.id] = group.name }
        }

        func append(_ owner: LegacyResource?, _ role: Role, _ name: String?, _ label: String?, _ valid: Bool,
                    missing: String? = nil) {
            rows.append(Self(owner: owner, role: role, name: name, source: label, valid: valid, missingGroup: missing))
        }
        func target(_ token: String, owner: LegacyResource, role: Role, alias: String? = nil) {
            if token == ProxyMember.direct.id || token == ProxyMember.reject.id {
                append(owner, role, token == ProxyMember.direct.id ? "DIRECT" : "REJECT", nil, true)
            } else if let name = personalNames[token] {
                append(owner, role, name, mine, personal?.unresolved.contains(token) != true)
            } else {
                let id = token.split(separator: ":").first.flatMap { UUID(uuidString: String($0)) }
                let source = id.flatMap { catalogs[$0] }
                let name = role == .ruleSet ? source?.ruleSets[token] : source?.node(id: token)?.name
                append(owner, role, name ?? alias, source?.label, source?.blocked == false && name != nil)
            }
        }
        func scope(_ value: NodeScope, owner: LegacyResource?) {
            for id in value.owners.sorted(by: { $0.uuidString < $1.uuidString }) {
                let source = catalogs[id]
                if value.nodes.contains(id) {
                    append(owner, .nodes, source?.label, nil, source?.blocked == false)
                }
                for token in (value.providers[id] ?? []).sorted() {
                    let name = source?.providers[token]
                    append(owner, .provider, name, source?.label, source?.blocked == false && name != nil)
                }
            }
        }

        scope(links.defaults, owner: nil)
        var remaining = links.groups
        for row in document[.groups] {
            let name = row.key(.groups)
            guard let options = links.groups[exact: name] else { continue }
            remaining[name] = nil
            let owner = LegacyResource(.groups, row)
            if options.type != row.type { append(owner, .groupType, row.title, nil, false) }
            for token in options.additions { target(token, owner: owner, role: .member) }
            if let custom = options.custom, !options.followDefaults { scope(custom, owner: owner) }
        }
        for name in remaining.keys.sorted() {
            append(nil, .missingGroup, document.hidesName(name) ? "••••" : name, nil, false, missing: name)
        }

        if !links.ruleSets.isEmpty || !links.ruleTargets.isEmpty {
            for row in document[.rules] {
                if Task.isCancelled { return [] }
                let rule = ParsedRule(row.yaml, scope: .source)
                let owner = LegacyResource(.rules, row)
                if let token = links.ruleTargets[exact: rule.target] {
                    target(token, owner: owner, role: .exit, alias: document.hidesName(rule.target) ? nil : rule.target)
                }
                var seen = Set<Data>()
                for key in rule.providers where seen.insert(Data(key.utf8)).inserted {
                    if let token = links.ruleSets[exact: key] {
                        target(token, owner: owner, role: .ruleSet, alias: document.hidesName(key) ? nil : key)
                    }
                }
            }
        }
        return rows
    }
}
