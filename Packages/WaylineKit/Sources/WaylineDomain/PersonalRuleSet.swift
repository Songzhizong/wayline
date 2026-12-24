import Foundation

/// Order is significant. The revision changes independently of proxy definitions.
public struct PersonalRuleSet: Codable, Sendable {
    public private(set) var version = 1
    public let revision: UUID
    public let rules: [PersonalRule]

    package init(revision: UUID = UUID(), rules: [PersonalRule] = []) {
        self.revision = revision
        self.rules = rules
    }

    func replacing(_ rows: [PersonalRule]) throws -> Self {
        for row in rows {
            if let issue = row.issue { throw SourceIssue.invalid(issue) }
        }
        return Self(rules: rows)
    }

    /// Coverage depends on enabled conditions and their order, never names or exits.
    public func hasSameCoverage(as other: Self) -> Bool {
        rules.lazy.filter(\.enabled).elementsEqual(other.rules.lazy.filter(\.enabled)) { a, b in
            a.id == b.id && a.addresses == b.addresses && a.processes == b.processes &&
            a.bundlePaths == b.bundlePaths && a.processPatterns == b.processPatterns &&
            a.ports == b.ports && a.transport == b.transport
        }
    }
}
