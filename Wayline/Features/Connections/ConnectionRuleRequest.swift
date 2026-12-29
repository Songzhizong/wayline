import SwiftUI
import WaylineApplication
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
    let id = UUID()
    let action: ConnectionRuleAction
    let item: Connection
    let ranges: [RuleAddressRange]
    let sniffed: String?
    let application: PersonalRule.Application?
    let revision: UUID
    let rules: [PersonalRule]
    let candidates: [PersonalRule]
    let scopes: [ConnectionRuleScope]

    init(_ action: ConnectionRuleAction, item: Connection, library: PersonalLibrary) {
        self.action = action
        self.item = item
        revision = library.ruleSet.revision
        rules = library.editableRules
        candidates = rules.flatMap { $0.isGroup ? $0.members : [$0] }
        var hosts = item.host.map { RuleDomainScopes.bundled.choices(for: $0) } ?? []
        // Verification uses the sniffed name when available. Keep the original
        // as an explicit alternative and never combine both by default. Blocking
        // still acts on the target the user selected in the connection table.
        let preferred = item.sniffHost.map { RuleDomainScopes.bundled.choices(for: $0) } ?? []
        if action != .block, case let .exact(name) = preferred.first, !ServerRegion.isIP(name),
           hosts.first?.title.caseInsensitiveCompare(name) != .orderedSame {
            hosts = preferred + hosts.filter { !preferred.contains($0) }
            sniffed = name
        } else { sniffed = nil }
        let ip = item.ip.flatMap { ServerRegion.isIP($0) ? RuleAddressRange.exact($0) : nil }
        if action != .block, let ip, !hosts.contains(ip) {
            ranges = hosts + [ip]
        } else {
            ranges = hosts.isEmpty ? [ip].compactMap { $0 } : hosts
        }
        let process = item.process
        let identity: PersonalRule.Application?
        if process.isCore {
            identity = nil
        } else if let bundle = process.bundle, RuleApplications.available(bundle, id: process.bundleID) {
            identity = .bundle(bundle)
        } else if let path = process.path, process.bundle == nil {
            identity = .executable(path)
        } else {
            identity = process.name.map(PersonalRule.Application.name)
        }
        var evidence = PersonalRule()
        if let identity { _ = try? evidence.addApplication(identity, identifier: process.bundleID) }
        application = evidence.applications.first
        // Joining only offers the creation form when there is no ordinary rule.
        let canCreate = action == .create || (action == .join && !candidates.contains { !$0.supportsQuickBlock })
        scopes = canCreate ? ConnectionRuleScope.choices(application: application, ranges: ranges, library: library.services) : []
    }

    var context: String {
        var parts = [item.process.label]
        if item.host != nil || item.ip != nil { parts.append(item.port > 0 ? item.target : item.hostName) }
        var description = parts.joined(separator: " → ")
        if !item.transport.isEmpty { description += " · " + item.transport }
        if item.exit.result != .unknown {
            let exit = item.exit.result == .proxy ? item.exit.name : item.exit.result.localizedTitle
            description += String(localized: " · 原出口 \(exit)", table: "Connections")
        }
        return description
    }

    var domainNote: String? {
        guard let sniffed else { return nil }
        if let original = item.host, !ServerRegion.isIP(original) {
            return String(localized: "嗅探域名 \(sniffed) · 原始域名 \(original)", table: "Connections")
        }
        return String(localized: "嗅探域名 \(sniffed)", table: "Connections")
    }

    var knownAddresses: [String] { [sniffed ?? item.host, item.ip].compactMap { $0 } }

    /// Filter the next observation by the address the user actually added.
    /// Keep the original connection intact as evidence, including its process.
    func verification(for rule: PersonalRule, preferring selection: [String]? = nil) -> VerificationRequest {
        let old = Set(rules.rule(id: rule.id)?.addresses ?? [])
        let added = selection ?? rule.addresses.filter { !old.contains($0) }
        var request = VerificationRequest(id: rule.id, seed: item)
        guard !added.isEmpty else { return request }
        for case let .exact(host) in ranges where RuleCoverage.includes(host, in: added) {
            var scope = VerificationScope(item)
            scope.host = host
            request.scope = scope
            break
        }
        return request
    }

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
        return RuleSheet(rule: draft, revision: revision, connection: self)
    }

    func warning(for rule: PersonalRule, in rules: [PersonalRule]) -> String? {
        if rules.parent(of: rule.id)?.enabled == false {
            return String(localized: "规则组已停用", table: "Rules")
        }
        guard rule.enabled else { return String(localized: "此规则已停用，保存后仍保持停用。", table: "Connections") }
        func matches(_ candidate: PersonalRule) -> Bool {
            RuleCoverage.matches(candidate, process: item.process, hosts: knownAddresses,
                                 port: item.port, transport: item.transport)
        }
        guard matches(rule) else {
            if let sniffed, let original = item.host,
               RuleCoverage.matches(rule, process: item.process, hosts: [original], port: item.port, transport: item.transport) {
                return String(localized: "原始目标符合条件，嗅探域名 \(sniffed) 不符合。请用新连接验证。", table: "Connections")
            }
            return String(localized: "按当前连接信息，其他条件可能不匹配。", table: "Connections")
        }
        let earlierRules = rules.resolvedRules.prefix { $0.id != rule.id }
        if let earlier = earlierRules.first(where: matches) {
            return String(localized: "此连接可能优先匹配「\(earlier.name)」。", table: "Connections")
        }
        if rule.exit == .unassigned {
            return String(localized: "命中此项后将按「其他流量」分流，跳过后续个人规则。", table: "Connections")
        }
        return nil
    }
}

/// Shortcuts set exactly the conditions shown in the form. The recorded exit
/// and port remain context, and only evidenced addresses suggest services.
struct ConnectionRuleScope: Hashable {
    let usesApp: Bool
    var address: String?
    var service: String?
    var evidence: String?

    static func choices(application: PersonalRule.Application?, ranges: [RuleAddressRange], library: RoutingServices) -> [Self] {
        var result = [Self]()
        let exact = ranges.compactMap { range -> String? in
            if case .exact(let value) = range { return value }
            return nil
        }
        if application != nil {
            if let host = exact.first { result.append(Self(usesApp: true, address: host)) }
            result.append(Self(usesApp: true))
        }
        for host in exact {
            if application != nil && host != exact.first { result.append(Self(usesApp: true, address: host)) }
            result.append(Self(usesApp: false, address: host))
        }
        guard !exact.isEmpty else { return result }
        for item in library.catalog where !library.retired.contains(item.id) {
            guard let entries = library.entries[item.id],
                  let source = exact.first(where: { RuleCoverage.includes($0, in: entries.map(\.text)) }) else { continue }
            if application != nil { result.append(Self(usesApp: true, service: item.id, evidence: source)) }
            result.append(Self(usesApp: false, service: item.id, evidence: source))
        }
        return result
    }

    func title(app: PersonalRule.Application?, library: RoutingServices) -> String {
        let name = app.map { value in
            let display = PersonalRule.ApplicationInput.condition(value).displayValue
            if case .bundle = value { return display }
            return value.scopeTitle + " " + display
        } ?? ""
        guard let target = service.map(library.name) ?? address else {
            return String(localized: "\(name) 的所有连接", table: "Connections")
        }
        return usesApp ? String(localized: "仅 \(name) 访问 \(target)", table: "Connections")
            : String(localized: "所有应用访问 \(target)", table: "Connections")
    }

    func apply(to rule: inout PersonalRule, original: PersonalRule) {
        rule.bundlePaths = usesApp ? original.bundlePaths : nil
        rule.bundleIdentifiers = usesApp ? original.bundleIdentifiers : nil
        rule.processes = usesApp ? original.processes : []
        rule.processPatterns = nil
        rule.addresses = address.map { [$0] } ?? []
        rule.serviceIDs = service.map { [$0] }
        rule.excludedAddresses = nil
        rule.ports = ""
        rule.transport = .any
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

    var menuTitle: String { title + " · " + detail }

    var hint: String? {
        switch self {
        case .exact: nil
        case .subdomains(let root): String(localized: "不包含 \(root) 本身。", table: "Connections")
        case .entireDomain(let root): String(localized: "同时匹配 \(root) 和 *.\(root)。", table: "Connections")
        }
    }
}
