import Foundation

/// Order is significant. The revision changes independently of proxy definitions.
public struct PersonalRuleSet: Codable, Sendable {
    public private(set) var version = 1
    public let revision: UUID
    public let rules: [PersonalRule]

    package init(revision: UUID = UUID(), rules: [PersonalRule] = []) {
        self.revision = revision
        var rows = rules
        if let index = rows.firstIndex(where: { $0.id == PersonalRule.blocklistID }) {
            rows[index].preserveCustomizedBlocklist()
        }
        self.rules = Self.prioritizingBlocklist(rows)
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(revision: try fields.decode(UUID.self, forKey: .revision),
                  rules: try fields.decode([PersonalRule].self, forKey: .rules))
        version = try fields.decode(Int.self, forKey: .version)
    }

    /// Older libraries allowed moving the preset. Keep every other rule in its original order.
    package static func prioritizingBlocklist(_ rules: [PersonalRule]) -> [PersonalRule] {
        guard let index = rules.firstIndex(where: \.supportsQuickBlock), index != 0 else { return rules }
        var ordered = rules
        let preset = ordered.remove(at: index)
        ordered.insert(preset, at: 0)
        return ordered
    }

    func replacing(_ rows: [PersonalRule]) throws -> Self {
        let hasBlocklist = rules.contains(where: \.supportsQuickBlock)
        if hasBlocklist, !rows.contains(where: \.supportsQuickBlock) {
            throw SourceIssue.invalid(String(localized: "拦截名单可以清空，但不能删除。", table: "Rules"))
        }
        for row in rows {
            if let issue = row.issue { throw SourceIssue.invalid(issue) }
        }
        // Editing other rules should not create a new backup entry for an untouched preset.
        if !hasBlocklist, let index = rows.firstIndex(of: .defaultBlocklist) {
            var stored = rows
            stored.remove(at: index)
            return Self(rules: stored)
        }
        return Self(rules: rows)
    }

    /// Coverage depends on enabled conditions and their order, never names or exits.
    public func hasSameCoverage(as other: Self) -> Bool {
        rules.resolvedRules.lazy.filter(\.participatesInRouting).elementsEqual(other.rules.resolvedRules.lazy.filter(\.participatesInRouting)) { a, b in
            a.id == b.id && a.addresses == b.addresses && a.processes == b.processes &&
            a.serviceIDs == b.serviceIDs && a.excludedAddresses == b.excludedAddresses && a.serviceAddresses == b.serviceAddresses &&
            a.bundlePaths == b.bundlePaths && a.processPatterns == b.processPatterns &&
            a.ports == b.ports && a.transport == b.transport
        }
    }
}
