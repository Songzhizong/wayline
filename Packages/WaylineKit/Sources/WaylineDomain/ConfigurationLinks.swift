import Foundation

/// A scope includes only resources owned by the named configuration.
public struct NodeScope: Codable, Equatable, Sendable {
    public var nodes: Set<UUID> = []
    public var providers: [UUID: Set<String>] = [:]
    public init() {}
    public var owners: Set<UUID> { nodes.union(providers.compactMap { $0.value.isEmpty ? nil : $0.key }) }
}

public struct MemberSettings: Codable, Equatable, Sendable {
    public var type: String
    public var keepOriginal = true
    public var removed: Set<String> = []
    public var additions: [String] = []
    // nil preserves the YAML's own member sources.
    public var followDefaults = false
    public var custom: NodeScope?
    public init(type: String) { self.type = type }
}

public struct ConfigurationLinks: Codable, Equatable, Sendable {
    public var defaults = NodeScope()
    public var groups: [String: MemberSettings] = [:]
    public var ruleTargets: [String:String] = [:]
    public var ruleSets: [String:String] = [:]
    public var identities: [String: UUID] = [:]
    public init() {}
    public func uses(_ token: String) -> Bool {
        if ruleTargets.values.contains(token) || ruleSets.values.contains(token) { return true }
        if defaults.providers.values.contains(where: { $0.contains(token) }) { return true }
        return groups.values.contains { group in
            group.additions.contains(token) || group.custom?.providers.values.contains { $0.contains(token) } == true
        }
    }

    public var dependencies: Set<UUID> {
        var result = defaults.owners
        for id in Array(ruleTargets.values) + Array(ruleSets.values) {
            if let owner = id.split(separator: ":").first.flatMap({ UUID(uuidString: String($0)) }) { result.insert(owner) }
        }
        for group in groups.values {
            if let custom = group.custom { result.formUnion(custom.owners) }
            for id in group.additions {
                if let owner = id.split(separator: ":").first.flatMap({ UUID(uuidString: String($0)) }) {
                    result.insert(owner)
                }
            }
        }
        return result
    }

    public func copied(from owner: UUID, to target: UUID, identities: [String:String] = [:]) -> Self {
        var copy = self
        func token(_ key: String) -> String {
            identities[key] ?? key.replacingOccurrences(of: owner.uuidString + ":", with: target.uuidString + ":")
        }
        func remap(_ scope: inout NodeScope) {
            if scope.nodes.remove(owner) != nil { scope.nodes.insert(target) }
            if let previous = scope.providers.removeValue(forKey: owner) {
                scope.providers[target] = Set(previous.map(token))
            }
        }
        remap(&copy.defaults)
        for (name, var group) in groups {
            if var custom = group.custom { remap(&custom); group.custom = custom }
            group.additions = group.additions.map(token)
            copy.groups[name] = group
        }
        return copy
    }
}
