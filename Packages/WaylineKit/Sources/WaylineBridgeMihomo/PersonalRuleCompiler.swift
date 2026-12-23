import Foundation
import Network
import WaylineApplication
import WaylineDomain

extension PersonalRule {
    private static func address(_ item: String) -> String {
        if item.contains("/") { return "IP-CIDR," + item }
        if IPv4Address(item) != nil { return "IP-CIDR," + item + "/32" }
        if IPv6Address(item) != nil { return "IP-CIDR," + item + "/128" }
        return (item.hasPrefix("*.") ? "DOMAIN-WILDCARD," : "DOMAIN,") + item
    }

    /// Resolve exit names only after allocating the runtime namespace. Never expand combinations.
    func expression(target: String) throws -> String {
        try validateConditions()
        guard GroupSettings.validName(target), !target.contains(","),
              target == target.trimmingCharacters(in: .whitespaces) else {
            throw SourceIssue.invalid(String(localized: "匹配项或出口包含不支持的逗号、括号、换行或首尾空格。", table: "Rules"))
        }
        var parts = [String]()
        func combine(_ op: String, _ items: [String]) -> String {
            items.count == 1 ? items[0] : op + ",(" + items.map { "(" + $0 + ")" }.joined(separator: ",") + ")"
        }
        if !applications.isEmpty {
            parts.append(combine("OR", applications.map { $0.predicate() }))
        }
        if !addresses.isEmpty { parts.append(combine("OR", addresses.map(Self.address))) }
        if !ports.isEmpty { parts.append("DST-PORT," + ports) }
        if transport != .any { parts.append("NETWORK," + transport.rawValue) }
        let parsed = ParsedRule(combine("AND", parts) + "," + target)
        if let issue = parsed.issue { throw SourceIssue.invalid(issue) }
        return parsed.raw
    }
}

private extension PersonalRule.Application {
    // mihomo scans parentheses before parsing nested rules, even when backslash-escaped.
    // Encode syntax as literal regexp2 hex escapes, including the escape character itself.
    private func escaped(_ text: String, pattern: Bool = false) -> String {
        text.unicodeScalars.map { scalar in
            if pattern && scalar == "?" { return "[^/]" }
            if #",()\.^$|?*+[]{}"#.unicodeScalars.contains(scalar) {
                return String(format: "\\x%02X", scalar.value)
            }
            return String(scalar)
        }.joined()
    }

    private var literal: String { escaped(value) }

    // Each star stays within one component. Commit to the earliest interior match
    // so repeated stars cannot cause combinatorial backtracking in regexp2.
    private func glob() -> String {
        let path = value.hasPrefix("/")
        let parts = (path ? String(value.dropFirst()) : value).components(separatedBy: "/")
        if !path && !value.unicodeScalars.contains(where: { ",()?".unicodeScalars.contains($0) }) {
            return "PROCESS-NAME-WILDCARD," + value
        }
        let body = parts.map { part in
            let pieces = part.components(separatedBy: "*")
            var result = escaped(pieces[0], pattern: true)
            for i in pieces.indices.dropFirst() {
                let suffix = escaped(pieces[i], pattern: true)
                result += i == pieces.count - 1 ? "[^/]*" + suffix : "(?>[^/]*?" + suffix + ")"
            }
            return result
        }.joined(separator: "/")
        return (path ? "PROCESS-PATH-REGEX,(?-i)^/" : "PROCESS-NAME-REGEX,^") + body + "\\z"
    }

    func predicate() -> String {
        let type: String
        switch self {
        case .namePattern, .pathPattern: return glob()
        case .bundle: return "PROCESS-PATH-REGEX,(?-i)^" + literal + "/[^/]"
        case .executable: type = "PROCESS-PATH"
        case .name: type = "PROCESS-NAME"
        }
        if value.unicodeScalars.contains(where: { ",()".unicodeScalars.contains($0) }) {
            return type + "-REGEX,^" + literal + "\\z"
        }
        return type + "," + value
    }
}

extension RulePlan {
    func prefix(resolve: (PersonalRule.Exit) throws -> String?) throws -> [(id: UUID, text: String)] {
        try personal.map { rule in
            if let issue = rule.issue { throw SourceIssue.invalid(issue) }
            guard let exit = rule.exit else { throw SourceIssue.stale }
            let target: String
            switch exit {
            case .direct: target = "DIRECT"
            case .reject: target = "REJECT"
            default:
                guard let name = try resolve(exit), !RuleChoices.builtins.contains(name) else { throw SourceIssue.invalid(String(localized: "个人规则出口失效，无法应用。", table: "Rules")) }
                target = name
            }
            return (rule.id, try rule.expression(target: target))
        }
    }
}
