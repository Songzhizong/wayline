import Foundation
import WaylineDomain

public enum ServiceSelection {
    // These are reviewed preset URLs. Never generate a request from service rules.
    private static let presets = [
        "https://github.com/": "github", "https://chatgpt.com/": "openai",
        "https://www.youtube.com/generate_204": "youtube", "https://claude.ai/": "claude",
        "https://gitlab.com/": "gitlab", "https://hub.docker.com/": "docker",
        "https://www.npmjs.com/": "npm", "https://gemini.google.com/": "google-ai",
        "https://www.netflix.com/": "netflix", "https://www.disneyplus.com/": "disney-plus",
        "https://web.telegram.org/": "telegram", "https://x.com/": "x", "https://www.reddit.com/": "reddit"
    ]

    public static func service(for target: ServiceTarget, in services: RoutingServices) -> String? {
        guard let id = presets[target.address], let host = host(target),
              services.entries[id]?.contains(where: { $0.matches(host) }) == true else { return nil }
        return id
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
