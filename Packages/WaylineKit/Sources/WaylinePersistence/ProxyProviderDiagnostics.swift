import Foundation
import WaylineDomain

struct ProxyProviderDiagnostics {
    private let paths: ProviderPathDiagnostics
    private let targets: Set<String>
    private let ambiguous: Set<String>
    private let groups: [Data: SourceRow]
    private let nodes: [SourceRow]

    private init(_ doc: SourceDocument) {
        paths = ProviderPathDiagnostics(doc)
        nodes = doc[.nodes]
        groups = Dictionary(doc[.groups].map { ($0.key(.groups).sourceKey, $0) }, uniquingKeysWith: { a, _ in a })
        targets = Set(nodes.map { $0.key(.nodes) } + SourceReferences.reserved).union(doc[.groups].map { $0.key(.groups) })
        ambiguous = doc.groupExclusions(index: nil)
    }

    static func validate(_ row: SourceRow, replacing old: SourceRow?, in doc: SourceDocument) throws {
        if let issue = Self(doc).check(row, replacing: old, editing: true).error { throw SourceIssue.invalid(issue) }
    }

    private func check(_ row: SourceRow, replacing old: SourceRow?, editing: Bool) -> ProviderPathDiagnostics.Finding {
        typealias Finding = ProviderPathDiagnostics.Finding
        let f = row.values, name = row.key(.proxyProviders)
        if let issue = row.providerIssue { return Finding(error: issue) }
        guard GroupSettings.validName(name), name == name.trimmingCharacters(in: .whitespaces), name != "default" else {
            return Finding(error: String(localized: "集合名称不能为空、包含首尾空格或控制字符，也不能使用保留名称 default。", table: "Subscriptions"))
        }
        guard ProxyProviderSettings.sources.contains(row.type) else { return Finding(error: String(localized: "请选择 HTTP、文件或内联来源。", table: "Subscriptions")) }
        var result = paths.check(.proxyProviders, row, excluding: old?.id, editing: editing)
        result.warning = result.warning ?? row.providerWarning
        if let incompatible = ProxyProviderSettings.incompatible(f) {
            if editing { return Finding(error: incompatible) }
            result.warning = incompatible
        }
        if let group = groups[name.sourceKey] {
            let staysPaused = old?.conflict == true && old?.key(.proxyProviders).utf8.elementsEqual(name.utf8) == true
            if !staysPaused && GroupYAML.createsProvider(group.values, nodes: nodes) == true {
                return Finding(error: String(localized: "策略组的静态成员会创建同名代理集合。", table: "Subscriptions"))
            }
            result.warning = String(localized: "与策略组同名，新增静态成员可能导致冲突。", table: "Subscriptions")
        }
        if row.type == "http" && !ProviderHTTP.validURL(f["url"] ?? "") {
            return Finding(error: String(localized: "请填写有效的 HTTP 或 HTTPS 下载地址。", table: "Subscriptions"))
        }
        if let url = f["health-check.url"], !url.isEmpty, !ProviderHTTP.validURL(url) {
            return Finding(error: String(localized: "请检查健康检查地址。", table: "Subscriptions"))
        }
        if f["health-check.enable"] == "true", (f["health-check.url"] ?? "").isEmpty {
            if editing { return Finding(error: String(localized: "启用健康检查时请填写检查地址。", table: "Subscriptions")) }
            result.warning = String(localized: "健康检查地址为空，集合自身不会定时检查。", table: "Subscriptions")
        }
        if let status = f["health-check.expected-status"], !status.isEmpty, !GroupYAML.validStatus(status) {
            return Finding(error: String(localized: "请检查预期状态码，最多 28 项，例如 200/204/301-302。", table: "Subscriptions"))
        }
        if let ip = f["override.ip-version"], !ProxyProviderSettings.ipVersions.contains(ip.lowercased()) {
            if editing { return Finding(error: String(localized: "请检查覆写的 IP 版本。", table: "Subscriptions")) }
            result.warning = String(localized: "无法识别 IP 版本，内核将使用双栈。", table: "Subscriptions")
        }
        if let issue = GroupYAML.filterIssue(f) {
            if issue.blocking { return Finding(error: issue.message) }
            result.warning = issue.message
        }
        if f["override.routing-mark"] != nil { result.warning = String(localized: "macOS 不支持 routing-mark。", table: "Subscriptions") }
        if f["dialer-proxy"] != nil && f["override.dialer-proxy"] != nil {
            result.warning = String(localized: "节点参数覆写中的拨号代理优先于集合级拨号代理。", table: "Subscriptions")
        }
        var dependencies = row.payloadDialers
        if let dialer = ProxyProviderYAML.dialer(f), !dialer.isEmpty { dependencies.insert(dialer) }
        if (Int(f["expressionCount"] ?? "") ?? 0) > 0 {
            result.warning = String(localized: "高级表达式可能改变节点和拨号依赖，请在 YAML 中核对。", table: "Subscriptions")
            if f["dynamicNode"] != nil { dependencies.removeAll() }
        }
        if row.type == "http", let proxy = f["proxy"], !proxy.isEmpty { dependencies.insert(proxy) }
        if !dependencies.isSubset(of: targets) { return Finding(error: String(localized: "下载代理或拨号代理不存在，请选择顶层节点、策略组或内置出口。", table: "Subscriptions")) }
        var previous = old?.payloadDialers ?? []
        if let old {
            if old.type == "http", let proxy = old.values["proxy"] { previous.insert(proxy) }
            if let value = ProxyProviderYAML.dialer(old.values) { previous.insert(value) }
        }
        if editing && !ambiguous.isDisjoint(with: dependencies.subtracting(previous)) {
            return Finding(error: String(localized: "下载代理或拨号代理重名，请先解决名称冲突。", table: "Subscriptions"))
        }
        return result
    }

    static func inspect(_ doc: inout SourceDocument) throws {
        guard !doc[.proxyProviders].isEmpty else { return }
        let lookup = Self(doc)
        var names = Set<String>()
        let graph = ProviderDependencies(doc)
        for row in doc[.proxyProviders] {
            try Task.checkCancellation()
            let name = row.key(.proxyProviders)
            var result = lookup.check(row, replacing: row, editing: false)
            if !names.insert(name).inserted { result.error = String(localized: "代理集合名称重复。", table: "Subscriptions") }
            let references = doc.references[.proxyProviders]?[row.id] ?? []
            doc.resources[.proxyProviders]?[row.id].providerUseCount = Set(references.filter { !$0.inactive }.map(\.location)).count
            doc.resources[.proxyProviders]?[row.id].dynamicUseCount = graph.dynamicCount
            let dependency = graph.check(row)
            result.error = result.error ?? dependency.error
            result.warning = dependency.warning ?? result.warning
            if let error = result.error {
                doc.errors.insert(.proxyProvider(name, error))
                doc.resources[.proxyProviders]?[row.id].providerIssue = error
            }
            doc.resources[.proxyProviders]?[row.id].providerWarning = result.warning
            if let message = result.error ?? result.warning, doc.proxyProviderNotices.count < 5 {
                doc.proxyProviderNotices[doc.notices.count] = row.id
                doc.notices.append(String(localized: "代理集合 #\(row.id + 1) · \(message)", table: "Subscriptions"))
            }
        }
    }
}

/// Keep download dependencies out of the mandatory dial graph. A cache, an
/// alternate member or an empty-fallback can make a cold-start cycle viable.
private struct ProviderDependencies {
    private var possible: [String:[String]]
    private var definite: [String:[String]]
    private var uses = [String:Set<String>]()
    private var dynamic = Set<String>()
    var dynamicCount: Int { dynamic.count }
    private var dialers = [String:Set<String>]()
    private var downloads = [String:String]()
    private var forced = [String:String]()

    init(_ doc: SourceDocument) {
        possible = doc.dependencyGraph(possible: true)
        definite = [:]
        for node in doc[.nodes] {
            if let dial = node.values["dialer-proxy"], !dial.isEmpty { definite[node.key(.nodes)] = [dial] }
        }
        for pool in doc[.proxyProviders] {
            let key = pool.key(.proxyProviders), f = pool.values
            var exits = pool.payloadDialers
            if let dialer = ProxyProviderYAML.dialer(f), !dialer.isEmpty { exits.insert(dialer) }
            dialers[key] = exits
            if pool.type == "http", let proxy = f["proxy"], !proxy.isEmpty { downloads[key] = proxy }
            if pool.type == "inline", pool.payloadCount == 1, pool.eligiblePayloadCount == 1, pool.providerWarning == nil,
               f["expressionCount"] == nil, exits.count == 1, f["filter"] == nil, f["exclude-filter"] == nil {
                forced[key] = exits.first
            }
        }
        for group in doc[.groups] {
            let key = group.key(.groups), f = group.values
            let all = GroupSettings.includes("include-all-providers", f)
            let list = GroupSettings.list(f["use"])
            if all { dynamic.insert(key) } else { uses[key] = Set(list) }
            guard !all, !GroupSettings.includes("include-all-proxies", f),
                  f["filter"] == nil, f["exclude-type"] == nil, f["exclude-filter"] == nil else { continue }
            let explicit = GroupSettings.list(f["proxies"])
            if explicit.count == 1 && list.isEmpty { definite[key] = explicit }
            if explicit.isEmpty, list.count == 1, let target = forced[list[0]] { definite[key] = [target] }
        }
    }

    func check(_ row: SourceRow) -> ProviderPathDiagnostics.Finding {
        let key = row.key(.proxyProviders)
        func reaches(_ starts: Set<String>, mandatory: Bool, download: Bool) -> Bool {
            var stack = Array(starts), seen = Set<String>()
            while let exit = stack.popLast() {
                guard seen.insert(exit).inserted else { continue }
                if mandatory {
                    if forced[key].map({ definite[exit] == [$0] }) == true, uses[exit] == [key] { return true }
                    stack += definite[exit] ?? []
                } else {
                    if dynamic.contains(exit) || uses[exit]?.contains(key) == true { return true }
                    stack += possible[exit] ?? []
                    for pool in uses[exit] ?? [] {
                        stack += dialers[pool] ?? []
                        if download, let proxy = downloads[pool] { stack.append(proxy) }
                    }
                }
            }
            return false
        }
        let starts = dialers[key] ?? []
        if forced[key] != nil && reaches(starts, mandatory: true, download: false) {
            return .init(error: String(localized: "内联节点经唯一成员策略组拨号，形成循环引用。", table: "Subscriptions"))
        }
        if let download = downloads[key], reaches([download], mandatory: false, download: true) {
            return .init(warning: String(localized: "下载路径依赖当前集合，首次加载可能失败。请检查备用节点、其他出口或空组回退。", table: "Subscriptions"))
        }
        if reaches(starts, mandatory: false, download: false) {
            return .init(warning: String(localized: "策略组选择此集合的节点时可能形成拨号循环，请核对成员和筛选条件。", table: "Subscriptions"))
        }
        return .init()
    }
}
