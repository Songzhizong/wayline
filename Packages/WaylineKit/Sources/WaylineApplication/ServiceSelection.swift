import Foundation
import WaylineDomain

public enum ServiceSelection {
    public static let overviewConcurrency = 3

    public static func service(for target: ServiceTarget, in services: RoutingServices) -> String? {
        guard let id = ServiceTarget.serviceIDs[target.address], let host = host(target),
              services.entries[id]?.contains(where: { $0.matches(host) }) == true else { return nil }
        return id
    }

    /// Only probe known URLs. A rule's addresses are match criteria, never request templates.
    public static func target(for rule: PersonalRule, in services: RoutingServices, saved: [ServiceTarget]) -> ServiceTarget? {
        let targets = ServiceTarget.presets.compactMap { preset -> (target: ServiceTarget, host: String)? in
            guard let name = host(preset) else { return nil }
            let target = saved.first { $0.address == preset.address && $0.valid } ?? preset
            return (target, name)
        }
        for member in rule.isGroup ? rule.members.filter(\.enabled) : [rule] {
            for id in member.serviceIDs ?? [] {
                if let match = targets.first(where: {
                    service(for: $0.target, in: services) == id &&
                    !RuleCoverage.includes($0.host, in: member.excludedAddresses ?? [])
                }) { return match.target }
            }
            if let match = targets.first(where: { RuleCoverage.includes($0.host, in: member.addresses) }) {
                return match.target
            }
        }
        return nil
    }

    public static func host(_ target: ServiceTarget) -> String? {
        guard target.valid, let url = URL(string: target.address), let raw = url.host(),
              !target.address.dropFirst((url.scheme?.count ?? 0) + 3).prefix(while: { !"/?".contains($0) }).hasSuffix(":")
        else { return nil }
        let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        return NodeSettings.validHost(host) ? host : nil
    }

    public static func related(_ rules: [PersonalRule], service: String?, host: String) -> [PersonalRule] {
        rules.resolvedRules.filter { rule in
            rule.id != PersonalRule.blocklistID &&
            (service.map { rule.serviceIDs?.contains($0) == true } == true ||
             rule.addresses.contains { $0.caseInsensitiveCompare(host) == .orderedSame })
        }
    }

    public static func draft(_ target: ServiceTarget, service: String?, exit: PersonalRule.Exit,
                             tcpOnly: Bool) throws -> PersonalRule {
        guard let host = host(target) else { throw SourceIssue.stale }
        var rule = PersonalRule()
        rule.name = target.name
        if let service { rule.serviceIDs = [service] }
        else { rule.addresses = [host] }
        if tcpOnly { rule.transport = .tcp }
        rule.exit = exit
        return rule
    }

    public static func rank(_ value: ServiceResult?) -> (Int, Int, Int) {
        guard let value else { return (3, 0, 0) }
        if value.state == .normal { return (0, 0, value.milliseconds) }
        if value.code > 0 {
            let category = switch value.code {
            case 300...399: 1
            case 401: 2
            case 403, 451: 3
            case 429: 4
            case 500...599: 5
            default: 6
            }
            return (1, category, value.milliseconds)
        }
        let failures: [ServiceResult.State] = [.timeout, .connection, .tls, .redirect]
        return (2, failures.firstIndex(of: value.state) ?? failures.count, 0)
    }
}
