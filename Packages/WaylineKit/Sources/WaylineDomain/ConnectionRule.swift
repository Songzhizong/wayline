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

/// Shared by the rule editor and historical site grouping. Mihomo still matches saved conditions.
public struct RuleDomainScopes: Sendable {
    private struct Node: Sendable {
        var children = [String: Int]()
        var rule = false
        var wildcard = false
        var exception = false
    }
    private var nodes = [Node()]

    public init(list: String) {
        for entry in list.split(whereSeparator: \.isNewline) where !entry.hasPrefix("//") {
            let wildcard = entry.hasPrefix("*.")
            let exception = entry.hasPrefix("!")
            var index = 0
            for label in entry.dropFirst(wildcard ? 2 : exception ? 1 : 0).split(separator: ".").reversed() {
                let key = String(label)
                if let next = nodes[index].children[key] {
                    index = next
                } else {
                    nodes[index].children[key] = nodes.count
                    index = nodes.count
                    nodes.append(Node())
                }
            }
            if wildcard { nodes[index].wildcard = true }
            else if exception { nodes[index].exception = true }
            else { nodes[index].rule = true }
        }
    }

    public static let bundled: RuleDomainScopes = {
        let list = Bundle.main.url(forResource: "PublicSuffixList", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return RuleDomainScopes(list: list ?? "")
    }()

    public func site(_ host: String) -> String {
        domainSite(host) ?? host
    }

    package func domainSite(_ host: String) -> String? {
        guard let ascii = normalizedDomain(host) else { return nil }
        return root(in: ascii).map { String(ascii[$0...]) } ?? host
    }

    // Only a registrable site without nested suffix rules can use a literal suffix comparison.
    package func coversSubdomains(_ site: String) -> Bool {
        guard let start = root(in: site), start == site.startIndex,
              site.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }) else { return false }
        var index = 0
        for label in site.split(separator: ".").reversed() {
            guard let child = nodes[index].children[String(label)] else { return true }
            index = child
        }
        return nodes[index].children.isEmpty && !nodes[index].wildcard
    }

    /// History already stores lowercase names. Only parse non-ASCII and unusual names as URLs.
    private func normalizedDomain(_ host: String) -> String? {
        guard !host.isEmpty else { return nil }
        if let last = host.utf8.last, (97...122).contains(last),
           host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }) {
            return host
        }
        guard !ServerRegion.isIP(host) else { return nil }
        return URL(string: "https://" + host)?.host?.lowercased()
    }

    // Scan from the TLD. Stop as soon as no longer PSL rule can match.
    private func root(in ascii: String) -> String.Index? {
        guard nodes.count > 1 else { return nil }
        var index = 0
        var end = ascii.endIndex
        var result: String.Index?
        while true {
            let dot = ascii.utf8[..<end].lastIndex(of: 46)
            let start = dot.map { ascii.utf8.index(after: $0) } ?? ascii.startIndex
            if index == 0 || nodes[index].wildcard { result = dot }
            guard let next = nodes[index].children[String(ascii[start..<end])] else { break }
            if nodes[next].exception { return start }
            if nodes[next].rule { result = dot }
            guard let dot else { break }
            end = dot
            index = next
        }
        guard let boundary = result else { return nil }
        return ascii.utf8[..<boundary].lastIndex(of: 46).map { ascii.utf8.index(after: $0) } ?? ascii.startIndex
    }

    public func choices(for target: String) -> [RuleAddressRange] {
        let host = target.hasSuffix(".") ? String(target.dropLast()) : target
        guard !host.contains("/"), !host.contains("*"), (try? PersonalRule.validateAddress(host)) != nil else { return [] }
        var result: [RuleAddressRange] = [.exact(host)]
        guard let ascii = normalizedDomain(host), let start = root(in: ascii) else { return result }
        let labels = ascii.split(separator: ".")
        guard let root = labels.firstIndex(where: { $0.startIndex == start }) else { return result }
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

    public var participatesInRouting: Bool { enabled && !isGroup && !isEmptyBlocklist }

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
