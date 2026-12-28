import SwiftUI
import WaylineDomain

enum ConnectionRuleAction { case create, join, block }

struct ConnectionRuleMenu: View {
    let perform: (ConnectionRuleAction) -> Void

    var body: some View {
        Button(String(localized: "创建分流规则…", table: "Connections"), systemImage: "plus") { perform(.create) }
        Button(String(localized: "加入已有规则…", table: "Connections"), systemImage: "folder.badge.plus") { perform(.join) }
    }
}

struct ConnectionRuleRequest: Identifiable {
    private static let domains: RuleDomainScopes = {
        let list = Bundle.main.url(forResource: "PublicSuffixList", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return RuleDomainScopes(list: list ?? "")
    }()

    let id = UUID()
    let action: ConnectionRuleAction
    let item: Connection
    let ranges: [RuleAddressRange]
    let application: PersonalRule.Application?
    let revision: UUID
    let rules: [PersonalRule]
    let candidates: [PersonalRule]

    init(_ action: ConnectionRuleAction, item: Connection, library: PersonalLibrary) {
        self.action = action
        self.item = item
        revision = library.ruleSet.revision
        rules = library.editableRules
        candidates = rules.flatMap { $0.isGroup ? $0.members : [$0] }
        let hosts = item.host.map { Self.domains.choices(for: $0) } ?? []
        let ip = item.ip.flatMap { ServerRegion.isIP($0) ? RuleAddressRange.exact($0) : nil }
        if action == .join, let ip, !hosts.contains(ip) {
            ranges = hosts + [ip]
        } else {
            ranges = hosts.isEmpty ? [ip].compactMap { $0 } : hosts
        }
        let process = item.process
        if let bundle = process.bundle, RuleApplications.available(bundle, id: process.bundleID) {
            application = .bundle(bundle)
        } else if let path = process.path, process.bundle == nil {
            application = .executable(path)
        } else {
            application = process.name.map(PersonalRule.Application.name)
        }
    }

    var knownAddresses: [String] { [item.host, item.ip].compactMap { $0 } }

    func addressRange(_ range: RuleAddressRange?, subnet: String?) throws -> RuleAddressRange {
        if let subnet {
            guard let ip = item.ip, let prefix = RuleCoverage.subnet(subnet, containing: ip) else {
                throw SourceIssue.invalid(String(localized: "请输入包含当前目标 IP 的有效网段。", table: "Connections"))
            }
            return .exact(prefix)
        }
        guard let range else {
            throw SourceIssue.invalid(String(localized: "此连接缺少可用的匹配条件。", table: "Connections"))
        }
        return range
    }

    var editor: RuleSheet {
        var draft = PersonalRule()
        if let application {
            switch application {
            case .bundle(let bundle):
                draft.bundlePaths = [bundle]
                if let id = item.process.bundleID { draft.bundleIdentifiers = [bundle:id] }
            default: draft.processes = [application.value]
            }
        }
        draft.addresses = ranges.first?.addresses ?? []
        if item.port > 0 { draft.ports = String(item.port) }
        return RuleSheet(rule: draft, revision: revision, fromConnection: true, ranges: ranges)
    }

    func warning(for rule: PersonalRule) -> String? {
        if rules.parent(of: rule.id)?.enabled == false {
            return String(localized: "规则组已停用", table: "Rules")
        }
        guard rule.enabled else { return String(localized: "此规则已停用，保存后仍保持停用。", table: "Connections") }
        if rule.exit == .unassigned {
            return String(localized: "命中此项后将按「其他流量」分流，跳过后续个人规则。", table: "Connections")
        }
        func matches(_ candidate: PersonalRule) -> Bool {
            RuleCoverage.matches(candidate, process: item.process, hosts: knownAddresses,
                                 port: item.port, transport: item.transport)
        }
        guard matches(rule) else {
            return String(localized: "按当前连接信息，其他条件可能不匹配。", table: "Connections")
        }
        let rules = self.rules.resolvedRules
        let index = rules.firstIndex(where: { $0.id == rule.id }) ?? rules.endIndex
        if let earlier = rules[..<index].first(where: matches) {
            return String(localized: "此连接可能优先匹配「\(earlier.name)」。", table: "Connections")
        }
        return nil
    }
}

extension RuleAddressRange {
    var title: String {
        switch self {
        case .exact(let host), .entireDomain(let host): host
        case .subdomains(let host): "*." + host
        }
    }

    var detail: String {
        switch self {
        case .exact(let host): ServerRegion.isIP(host) ? String(localized: "仅此 IP", table: "Connections") : String(localized: "仅此域名", table: "Connections")
        case .subdomains: String(localized: "所有子域名", table: "Connections")
        case .entireDomain: String(localized: "主域名及所有子域名", table: "Connections")
        }
    }

    var menuTitle: String {
        if case .entireDomain = self { return title + " · " + detail }
        return title
    }

    var hint: String? {
        switch self {
        case .exact: nil
        case .subdomains(let root): String(localized: "不包含 \(root) 本身。", table: "Connections")
        case .entireDomain(let root): String(localized: "同时匹配 \(root) 和 *.\(root)。", table: "Connections")
        }
    }
}
