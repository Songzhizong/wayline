import Foundation

public enum RuleAddressRange: Hashable, Sendable {
    case exact(String)
    case subdomains(String)
    case entireDomain(String)

    public var addresses: [String] {
        switch self {
        case .exact(let host): [host]
        case .subdomains(let host): ["*." + host]
        case .entireDomain(let host): [host, "*." + host]
        }
    }
}

/// Only used to suggest scopes in the editor. Mihomo still matches the saved conditions.
public struct RuleDomainScopes: Sendable {
    private let suffixes: Set<String>

    public init(list: String) {
        suffixes = Set(list.split(whereSeparator: \.isNewline).lazy.filter { !$0.hasPrefix("//") }.map(String.init))
    }

    public func choices(for target: String) -> [RuleAddressRange] {
        let host = target.hasSuffix(".") ? String(target.dropLast()) : target
        guard !host.contains("/"), !host.contains("*"), (try? PersonalRule.validateAddress(host)) != nil else { return [] }
        var result: [RuleAddressRange] = [.exact(host)]
        guard !suffixes.isEmpty, !ServerRegion.isIP(host), host.contains("."),
              let ascii = URL(string: "https://" + host)?.host?.lowercased() else { return result }
        let labels = ascii.split(separator: ".")
        guard labels.count > 1 else { return result }
        // Longest matching PSL rule wins. Exceptions remove the leftmost label.
        var count = 1
        for i in labels.indices {
            let suffix = labels[i...].joined(separator: ".")
            if suffixes.contains("!" + suffix) {
                count = labels.count - i - 1
                break
            }
            if suffixes.contains(suffix) || suffixes.contains("*." + labels.dropFirst(i + 1).joined(separator: ".")) {
                count = labels.count - i
                break
            }
        }
        guard labels.count > count else { return result }
        let root = labels.count - count - 1
        for i in labels.indices.dropFirst().prefix(root) {
            result.append(.subdomains(labels[i...].joined(separator: ".")))
        }
        result.append(.entireDomain(labels[root...].joined(separator: ".")))
        return result
    }
}

extension PersonalRule {
    /// A stable identity survives renames, reordering and backups. Copies get a new ID.
    public static let blocklistID = UUID(uuidString: "24F9B099-AEB9-4E97-B136-094A338CB4D1")!

    static var defaultBlocklist: Self {
        .blocklist(named: String(localized: "拦截名单", table: "Rules"))
    }

    public static func blocklist(named name: String) -> Self {
        var rule = Self(id: blocklistID)
        rule.name = name
        rule.exit = .reject
        return rule
    }

    public var supportsQuickBlock: Bool {
        !isGroup && !hasServices && excludedAddresses == nil && id == Self.blocklistID && exit == .reject && applications.isEmpty && ports.isEmpty && transport == .any
    }

    public var isEmptyBlocklist: Bool { id == Self.blocklistID && addresses.isEmpty }

    public var participatesInRouting: Bool { enabled && exit != .unassigned && !isGroup && !isEmptyBlocklist }

    public enum Addition: Sendable {
        case application(Application, identifier: String?)
        case address(RuleAddressRange)
    }

    func adding(_ addition: Addition, known: [String] = []) throws -> (rule: Self, restores: Bool) {
        var result = self
        var restores = false
        switch addition {
        case .application(let app, let identifier):
            guard id != Self.blocklistID else {
                throw SourceIssue.invalid(String(localized: "拦截名单只能按目标地址拒绝连接。", table: "Rules"))
            }
            if !RuleCoverage.includes(app, in: applications) {
                try result.addApplication(app, identifier: identifier)
            }
        case .address(let scope):
            for value in scope.addresses {
                switch RuleCoverage.addition(value, to: self, known: known) {
                case .covered: continue
                case .restoresExcluded: restores = true
                case .uncovered: break
                }
                try Self.validateAddress(value)
                result.addresses.append(value)
            }
        }
        return (result, restores)
    }
}

/// A quick append changes one column. Filling an unrestricted column narrows the rule.
public struct ConnectionRuleChange: Sendable {
    public let rule: PersonalRule
    public let narrows: Bool
    public let duplicate: Bool
    public let restoresExcluded: Bool
    public let rows: [PersonalRule]

    public init(rules: [PersonalRule], target: PersonalRule, addition: PersonalRule.Addition,
                knownAddresses: [String] = []) throws {
        guard !target.isGroup, rules.rule(id: target.id) == target else { throw SourceIssue.stale }
        let (updated, restores) = try target.adding(addition, known: knownAddresses)
        restoresExcluded = restores
        if let issue = updated.issue { throw SourceIssue.invalid(issue) }
        var next = rules
        try next.storeRule(updated, in: rules.parent(of: target.id)?.id)
        switch addition {
        case .application:
            narrows = target.applications.isEmpty
        case .address:
            narrows = target.addresses.isEmpty && !target.hasServices && !target.supportsQuickBlock
        }
        rule = updated
        duplicate = updated == target
        rows = PersonalRuleSet.prioritizingBlocklist(next)
    }
}
