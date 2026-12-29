import SwiftUI
import WaylineDomain

/// Keep the original condition indices so filtered row actions still edit the full rule.
struct RuleSearch {
    static var blockAction: String { String(localized: "拒绝连接", table: "Rules") }

    let query: String
    let applications: [Int]
    let addresses: [Int]
    private(set) var exclusions = [Int]()

    private var excluded = false
    private var supplemented = false
    init?(rule: PersonalRule, query: String, services: RoutingServices? = nil, outlet: @autoclosure () -> RuleOutlet) {
        self.query = query
        guard !query.isEmpty else {
            applications = []
            addresses = []
            return
        }
        let apps = rule.applications
        applications = apps.indices.filter { apps[$0].summary.localizedCaseInsensitiveContains(query) }
        let addressQuery = query.contains(".") || query.contains(":")
        func matches(_ value: String) -> Bool {
            value.localizedCaseInsensitiveContains(query) || (addressQuery && RuleCoverage.includes(query, in: [value]))
        }
        addresses = rule.addresses.indices.filter { matches(rule.addresses[$0]) }
        if rule.hasServices {
            let values = rule.excludedAddresses ?? []
            exclusions = values.indices.filter { matches(values[$0]) }
            excluded = !exclusions.isEmpty && RuleCoverage.includes(query, in: values)
            supplemented = excluded && RuleCoverage.includes(query, in: rule.addresses)
            if !exclusions.isEmpty || (addressQuery && RuleCoverage.includes(query, in: rule.serviceAddresses ?? [])) ||
                (rule.serviceIDs ?? []).contains(where: { services?.service($0)?.matches(query) == true }) { return }
        }
        if applications.isEmpty && addresses.isEmpty {
            let exit = outlet()
            var fields = [rule.name, rule.ports, rule.transport.localizedTitle, exit.title, exit.detail]
            fields += rule.serviceIDs ?? []
            if !addressQuery { fields += rule.serviceAddresses ?? [] }
            if !addressQuery { fields += rule.excludedAddresses ?? [] }
            if rule.supportsQuickBlock { fields.append(Self.blockAction) }
            guard fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { return nil }
        }
    }

    var subtitle: String? {
        if excluded {
            return supplemented ? String(localized: "服务已排除，自定义地址已补回", table: "Rules")
                : String(localized: "已从服务范围排除", table: "Rules")
        }
        return switch (applications.count, addresses.count) {
        case (0, 0): nil
        case (0, 1): String(localized: "1 个地址匹配", table: "Rules")
        case (0, let n): String(localized: "\(n) 个地址匹配", table: "Rules")
        case (1, 0): String(localized: "1 个应用匹配", table: "Rules")
        case (let n, 0): String(localized: "\(n) 个应用匹配", table: "Rules")
        case (let a, let b): String(localized: "\(a + b) 项匹配", table: "Rules")
        }
    }

    func text(_ value: String) -> Text {
        guard !query.isEmpty else { return Text(verbatim: value) }
        return Text(highlighted(value))
    }

    func highlighted(_ value: String) -> AttributedString {
        var result = AttributedString()
        var rest = value[...]
        while let range = rest.range(of: query, options: .caseInsensitive, locale: .current), !range.isEmpty {
            result.append(AttributedString(rest[..<range.lowerBound]))
            var hit = AttributedString(rest[range])
            hit.backgroundColor = Color.yellow.opacity(0.8)
            hit.foregroundColor = Color.black
            result.append(hit)
            rest = rest[range.upperBound...]
        }
        result.append(AttributedString(rest))
        return result
    }
}
