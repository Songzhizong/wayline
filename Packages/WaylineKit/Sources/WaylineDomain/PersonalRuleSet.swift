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
        self.rules = rows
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
        if !hasBlocklist, rows.first == .defaultBlocklist {
            return Self(rules: Array(rows.dropFirst()))
        }
        return Self(rules: rows)
    }

    /// Coverage depends on enabled conditions and their order, never names or exits.
    public func hasSameCoverage(as other: Self) -> Bool {
        rules.lazy.filter(\.participatesInRouting).elementsEqual(other.rules.lazy.filter(\.participatesInRouting)) { a, b in
            a.id == b.id && a.addresses == b.addresses && a.processes == b.processes &&
            a.bundlePaths == b.bundlePaths && a.processPatterns == b.processPatterns &&
            a.ports == b.ports && a.transport == b.transport
        }
    }
}
