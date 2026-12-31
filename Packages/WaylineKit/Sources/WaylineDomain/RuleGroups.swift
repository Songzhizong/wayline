import Foundation

extension Array where Element == PersonalRule {
    /// One matching sequence for the compiler, coverage analysis and connection previews.
    public var resolvedRules: [PersonalRule] {
        flatMap { row -> [PersonalRule] in
            guard row.isGroup else { return [row] }
            var children = row.members
            if !row.enabled {
                for i in children.indices { children[i].enabled = false }
            }
            return children
        }
    }

    /// Each saved reference once, including inactive custom members.
    public var exitOwners: [PersonalRule] {
        flatMap { row -> [PersonalRule] in
            [row] + (row.groupedRules ?? []).filter(\.hasCustomExit).map { member in
                var result = member
                result.enabled = row.enabled && member.enabled
                return result
            }
        }
    }

    public func topLevelIndex(of id: UUID) -> Int? {
        firstIndex { $0.id == id || $0.groupedRules?.contains { $0.id == id } == true }
    }

    public func parent(of id: UUID) -> PersonalRule? {
        first { $0.groupedRules?.contains { $0.id == id } == true }
    }

    public func rule(id: UUID) -> PersonalRule? {
        guard let i = topLevelIndex(of: id) else { return nil }
        if self[i].id == id { return self[i] }
        var member = self[i].groupedRules?.first { $0.id == id }
        if member?.hasCustomExit == false { member?.exit = self[i].exit }
        return member
    }

    /// Insert, duplicate or update in the requested scope. A stale parent must never
    /// turn a child into an independent routing decision.
    public mutating func storeRule(_ rule: PersonalRule, in group: UUID? = nil, after: UUID? = nil) throws {
        if let group {
            guard !rule.isGroup, rule.id != PersonalRule.blocklistID,
                  let i = firstIndex(where: { $0.isGroup && $0.id == group }) else { throw SourceIssue.stale }
            var children = self[i].members
            try children.storeRule(rule, after: after)
            self[i].members = children
        } else if let i = firstIndex(where: { $0.id == rule.id }) {
            self[i] = rule
        } else if let after {
            guard let i = firstIndex(where: { $0.id == after }) else { throw SourceIssue.stale }
            insert(rule, at: i + 1)
        } else {
            append(rule)
        }
    }

    public mutating func removeRule(_ id: UUID) throws {
        guard id != PersonalRule.blocklistID, let i = topLevelIndex(of: id) else { throw SourceIssue.stale }
        if self[i].id == id { remove(at: i) }
        else { self[i].members.removeAll { $0.id == id } }
    }

    public mutating func moveRule(_ id: UUID, to group: UUID?) throws {
        guard let row = rule(id: id), !row.isGroup, id != PersonalRule.blocklistID,
              parent(of: id)?.id != group else { throw SourceIssue.stale }
        if let group {
            guard contains(where: { $0.id == group && $0.isGroup }) else { throw SourceIssue.stale }
            try removeRule(id)
            try storeRule(row, in: group)
        } else if let owner = parent(of: id) {
            var detached = row
            detached.hasCustomExit = false
            detached.enabled = owner.enabled && row.enabled
            try removeRule(id)
            try storeRule(detached, after: owner.id)
        }
    }

    public mutating func dissolveGroup(_ id: UUID) throws {
        guard let i = firstIndex(where: { $0.id == id && $0.isGroup }) else { throw SourceIssue.stale }
        var detached = [self[i]].resolvedRules
        for index in detached.indices { detached[index].hasCustomExit = false }
        replaceSubrange(i...i, with: detached)
    }
}
