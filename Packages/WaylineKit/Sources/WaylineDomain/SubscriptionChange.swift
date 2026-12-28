import Foundation

/// A bounded, redacted account of one successful replacement. No YAML or credentials.
public struct SubscriptionChange: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, CaseIterable {
        case added, removed, modified, moved
    }

    public struct Field: Codable, Sendable, Equatable {
        public let name: String
        public let before, after: String?
        public let changed: Bool
        package init(_ name: String, _ before: String?, _ after: String?, changed: Bool? = nil) {
            self.name = name
            self.before = before
            self.after = after
            self.changed = changed ?? (before != after)
        }
    }

    /// One occurrence in a declared proxies/use list. Positions are one-based.
    public struct Member: Codable, Sendable, Equatable {
        public let name: String
        public let type: String?
        public let token: String?
        public let before, after: Int?
        public var action: Action { before == nil ? .added : after == nil ? .removed : .moved }

        package init(name: String, type: String?, token: String?, before: Int?, after: Int?) {
            self.name = name
            self.type = type
            self.token = token
            self.before = before
            self.after = after
        }
    }

    public struct Membership: Codable, Sendable, Equatable {
        public let key: String
        public let edits: [Member]
        public let total: Int
        package init(_ key: String, edits: [Member], total: Int) {
            self.key = key
            self.edits = edits
            self.total = total
        }
    }

    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let name, type: String
        public let actions: [Action]
        public let before, after: Int?
        public let fields: [Field]
        // Older records only have flat fields. Never infer missing historical rows from today's source.
        public let memberships: [Membership]?
        public let context: [Field]?
        package init(id: String, name: String, type: String, actions: [Action],
                     before: Int?, after: Int?, fields: [Field],
                     memberships: [Membership]? = nil, context: [Field]? = nil) {
            self.id = id
            self.name = name
            self.type = type
            self.actions = actions
            self.before = before
            self.after = after
            self.fields = fields
            self.memberships = memberships
            self.context = context
        }
    }

    public struct Section: Codable, Sendable, Equatable, Identifiable {
        public let kind: ResourceKind
        public var id: ResourceKind { kind }
        public let before, after: Int
        public package(set) var total = 0
        public package(set) var counts = [Action:Int]()
        public package(set) var items = [Item]()
        package init(_ kind: ResourceKind, before: Int, after: Int) {
            self.kind = kind
            self.before = before
            self.after = after
        }
    }

    public let sections: [Section]
    public let otherChanged: Bool
    // Older events only recorded the presence of a change.
    public package(set) var changedSettings: [String]?
    public package(set) var impacts = [SubscriptionImpact]()
    public package(set) var unverified = false
    public var count: Int { sections.reduce(0) { $0 + $1.total } }
    public var changed: Bool { count > 0 || otherChanged || !impacts.isEmpty }
    package init(sections: [Section], otherChanged: Bool) {
        self.sections = sections
        self.otherChanged = otherChanged
    }
}

public struct SubscriptionImpact: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case rule, ruleGroup, chain, link, group, membership, favorite, source, global
    }
    public enum Severity: Int, Codable, Sendable, CaseIterable { case action, attention, information }
    public enum Status: String, Sendable, CaseIterable { case broken, attention, resolved, restored, inactive, unknown, information }
    public enum Reason: String, Codable, Sendable {
        case missing, empty, fewer, favorite, blocked, changed, unverified, restored, inactive
    }

    public struct Step: Codable, Sendable, Equatable {
        public let id, name: String
        public let kind: Kind?
        public let owner: UUID?
        package init(_ id: String, _ name: String, kind: Kind? = nil, owner: UUID? = nil) {
            self.id = id
            self.name = SourcePrivacy.sensitive(name) || name.utf8.count > 256 ? "••••" : name
            self.kind = kind
            self.owner = owner
        }
    }

    public let subject: Step
    public var id: String { subject.id }
    public let severity: Severity
    public let reason: Reason
    public let path: [Step]
    public let causes: [String]
    public let remaining: Int?
    public let activeRules: Int?

    /// The editable owner of the final edge, not the resource at its destination.
    public var referenceOwner: Step? {
        guard path.count >= 2, path.last?.kind == nil else { return nil }
        let step = path[path.count - 2]
        guard step.kind != .favorite, step.kind != nil else { return nil }
        return step
    }

    public func sharesReference(with other: Self) -> Bool {
        guard let owner = referenceOwner else { return false }
        return owner.id == other.referenceOwner?.id && path.last?.id == other.path.last?.id
    }
    package init(subject: Step, severity: Severity, reason: Reason, path: [Step],
                 causes: [String], remaining: Int?, activeRules: Int?) {
        self.subject = subject
        self.severity = severity
        self.reason = reason
        self.path = path
        self.causes = causes
        self.remaining = remaining
        self.activeRules = activeRules
    }
}
