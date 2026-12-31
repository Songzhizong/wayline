import Foundation
import WaylineDomain

extension SourceDocument {
    /// SubscriptionStore marks every local row as editable (.added). These
    /// rows still belong to the source file, not to an override block.
    package func ruleOrigin(_ row: SourceRow) -> ResourceOrigin {
        local && row.origin == .added ? .original : row.origin
    }

    package func parsedRule(at index: Int) -> ParsedRule {
        let row = self[.rules][index]
        // FINAL depends on the row's origin and position after merging.
        if parsedRules.indices.contains(index), parsedRules[index].type != "FINAL",
           parsedRules[index].raw.utf8.elementsEqual(row.yaml.utf8) {
            return parsedRules[index]
        }
        return ParsedRule(row.yaml, scope: ruleOrigin(row).custom ? .routing : .source)
    }
}

/// Conditions stay in their original document. An index is meaningful only for this exact revision.
public struct ConfigurationRules: Sendable {
    public struct Binding: Sendable {
        public let index: Int
        public let target: String
        public let sets: [String]
    }
    public let source, version: UUID
    public let revision: Int
    let overrideDigest: Data?
    public let rows: [Binding]
    public let subrules: [String: [Binding]]
    public let fallback: String?
    public let fallbackIndex: Int?
    public let truncated: Bool
    let required: Set<String>

    public func matches(_ catalog: ConfigurationCatalog) -> Bool {
        source == catalog.id && version == catalog.version && revision == catalog.revision && overrideDigest == catalog.overrideDigest
    }

    public init(_ doc: SourceDocument) throws {
        guard !doc.mergeBlocked, !doc.damagedOverrides else { throw SourceIssue.stale }
        overrideDigest = doc.overrideDigest
        source = doc.id
        version = doc.version
        revision = doc.revision
        var targets = doc.enabled ? doc.links.ruleTargets : [:]
        var providers = doc.enabled ? doc.links.ruleSets : [:]
        for name in RuleChoices.builtins { targets[name] = "builtin:" + name }
        for kind in [ResourceKind.nodes, .groups, .ruleProviders] {
            for row in doc[kind] {
                let id = ConfigurationCatalog.identity(doc, row, kind)
                if kind == .ruleProviders { providers[row.key(kind)] = id }
                else { targets[row.key(kind)] = (kind == .groups ? "group:" : "") + id }
            }
        }
        var pending = [String]()
        var required = Set<String>()
        var truncated = false
        func bind(_ list: some RandomAccessCollection<ParsedRule>, main: Bool) throws -> ([Binding], String?) {
            var result = [Binding]()
            for (i, rule) in list.enumerated() {
                if i.isMultiple(of: 512) { try Task.checkCancellation() }
                guard rule.issue == nil, rule.type != "FINAL" || (main && !doc.ruleOrigin(doc[.rules][i]).custom) else { throw SourceIssue.invalid(String(localized: "请检查配置规则。", table: "Subscriptions")) }
                let target: String
                if rule.type == "SUB-RULE" {
                    pending.append(rule.target)
                    target = "sub:" + rule.target
                } else {
                    guard let token = targets[exact: rule.target] else { throw SourceIssue.invalid(String(localized: "配置规则出口失效。", table: "Subscriptions")) }
                    target = token
                    required.insert(token)
                }
                let sets = rule.providers.compactMap { providers[exact: $0] }
                guard sets.count == rule.providerRanges.count else { throw SourceIssue.invalid(String(localized: "规则集引用失效。", table: "Subscriptions")) }
                required.formUnion(sets)
                let end = rule.type == "MATCH" || rule.type == "FINAL"
                if !main || !end { result.append(Binding(index: i, target: target, sets: sets)) }
                if end {
                    if i + 1 < list.count { truncated = true }
                    return (result, target)
                }
            }
            return (result, nil)
        }
        let rules = doc[.rules].indices.lazy.map(doc.parsedRule(at:))
        (rows, fallback) = try bind(rules, main: true)
        fallbackIndex = fallback == nil ? nil : rows.count
        var nested = [String: [Binding]]()
        while let name = pending.popLast() {
            guard nested[name] == nil else { continue }
            guard doc.subRuleNames.contains(name) else { throw SourceIssue.invalid(String(localized: "子规则不存在。", table: "Subscriptions")) }
            nested[name] = try bind(doc.subRules[name] ?? [], main: false).0
        }
        subrules = nested
        self.required = required
        self.truncated = truncated
    }
}

/// A version-bound plan, never a second editable YAML copy. Edges are not group candidates.
public struct EffectiveConfiguration: Sendable {
    public struct Personal: Sendable {
        public static let otherTraffic = "routing:other"
        public let id: UUID
        public let target: String
    }
    public let mode: RoutingMode
    public let unresolvedGroups: Set<String>
    public let personal: [Personal]
    public let rules: ConfigurationRules?
    public let fallback: String
    public let dependencies: [String: [String]]
    public let members: [String: [String]]
    public let pools: [String: [String]]
    // Native global name deduplication precedes type exclusions. Preserve
    // explicit names hidden from the preview until pool expansion finishes.
    package let excludedNames: [String: Set<Data>]
    package let compatible: [String: [ConfigurationCatalog.CompatibleMember]]
    package let healthOnly: Set<String>
    /// Known paths before native provider loading.
    package let activeGroups: Set<String>
    /// Saved identities take precedence over name-based YAML defaults.
    package let removedChoices: [String: String]
    package let pinnedGroups: Set<String>
    public let selections: [String: String]
    public let pending: Set<String>
    public let versions: [UUID: SourceVersion]
    public let libraryRevision: UUID
    public let ruleRevision: UUID
    public let serviceRevision: UUID?

    public struct SourceVersion: Sendable, Equatable {
        public let version: UUID
        public let revision: Int
        public let digest: Data?
    }

    /// Fetch definitions only at the consumer boundary, never pass an entire source to the kernel.
    public func resources(in doc: SourceDocument) throws -> [ResourceKind: [SourceRow]] {
        guard let stamp = versions[doc.id], stamp.version == doc.version, stamp.revision == doc.revision,
              stamp.digest == doc.overrideDigest, !doc.mergeBlocked, !doc.damagedOverrides else { throw SourceIssue.stale }
        var result = [ResourceKind: [SourceRow]]()
        for kind in ResourceKind.allCases where kind != .rules {
            result[kind] = doc[kind].filter {
                let id = ConfigurationCatalog.identity(doc, $0, kind)
                return dependencies[(kind == .groups ? "group:" : "") + id] != nil
            }
        }
        if rules?.source == doc.id, let rules {
            result[.rules] = try rules.rows.map { row in
                guard doc[.rules].indices.contains(row.index) else { throw SourceIssue.stale }
                return doc[.rules][row.index]
            }
        }
        return result
    }
}

public enum ConfigurationComposer {
    public struct RuleFailure: Equatable, Sendable {
        public enum Reason: Equatable, Sendable {
            case node(String), missingExit, dependency, cycle
            case chain(UUID, String, entry: Bool)
            case group(String, String, GroupProblem)
            case services([String]), condition(String)

            fileprivate var isOutlet: Bool {
                switch self {
                case .services, .condition: false
                default: true
                }
            }
        }
        public enum GroupProblem: Sendable { case empty, selection, members }

        public let id: UUID
        public let name: String
        public let reason: Reason

        public var isOutlet: Bool { reason.isOutlet }

        public var detail: String {
            switch reason {
            case .node(let node): String(localized: "找不到配置节点「\(node)」。", table: "Rules")
            case .missingExit: String(localized: "找不到指定的流量出口。", table: "Rules")
            case .dependency: String(localized: "出口依赖的代理资源不可用。", table: "Rules")
            case .cycle: Issue.cycle.message
            case .chain(_, let chain, true): String(localized: "代理链「\(chain)」的第一跳没有可用入口。", table: "Rules")
            case .chain(_, let chain, false): String(localized: "代理链「\(chain)」的第二跳出口不可用。", table: "Rules")
            case .group(_, let group, .empty): String(localized: "策略组「\(group)」没有成员。", table: "Rules")
            case .group(_, let group, .selection): String(localized: "策略组「\(group)」原选中的成员不可用。", table: "Rules")
            case .group(_, let group, .members): String(localized: "策略组「\(group)」的成员引用失效。", table: "Rules")
            case .services(let ids): String(localized: "缺少服务数据 · \(ids.joined(separator: "、"))", table: "Rules")
            case .condition(let message): message
            }
        }

        public var message: String {
            String(localized: "分流规则「\(name)」未能应用。\(detail)", table: "Rules")
        }
    }

    public enum Issue: Error, Equatable, Sendable {
        case configuration, fallback, personal(RuleFailure), global, group(String), missing, cycle, library
        public var message: String {
            switch self {
            case .library: String(localized: "个人代理和规则读取失败，请重新读取。", table: "Subscriptions")
            case .configuration: String(localized: "当前配置不可用，请检查「配置来源」。", table: "Subscriptions")
            case .fallback: String(localized: "缺少默认出口，请在配置规则中添加兜底规则。", table: "Subscriptions")
            case .personal(let failure): failure.message
            case .global: String(localized: "全局出口不可用，请重新选择。", table: "Subscriptions")
            case .group(let name): String(localized: "「\(name)」的成员不可用，请检查来源和选择。", table: "Subscriptions")
            case .missing: String(localized: "分流所需的资源失效，请检查配置引用。", table: "Subscriptions")
            case .cycle: String(localized: "策略组、集合或代理链存在循环引用。", table: "Subscriptions")
            }
        }
    }

    public static func compose(route: GlobalRoute, preview: ConfigurationCatalog.Preview?,
                               rules: ConfigurationRules?, library: PersonalLibrary, personal: PersonalCatalog?,
                               paused: Bool, mode: RoutingMode, measurementNodes: Set<String> = []) throws -> EffectiveConfiguration {
        let active = route.sources.first { $0.key == route.profile }
        let plan = RulePlan(library.rules, paused: paused, mode: mode, global: route)
        // A damaged current profile is intentionally absent from route.sources. Direct mode and
        // a pinned personal outlet must remain usable without consulting its broken rules.
        if let active, let preview {
            guard preview.source == active.id, preview.version == active.version,
                  preview.revision == active.revision, preview.digest == active.overrideDigest else { throw Issue.configuration }
        }
        let groups = active == nil ? [] : preview?.groups ?? []
        let fallback: String
        var required = Set<String>()
        var bound: ConfigurationRules?
        switch mode {
        case .rule:
            guard let active, let rules, rules.matches(active), preview != nil else { throw Issue.configuration }
            bound = rules
            if let end = rules.fallback { fallback = end }
            else if !active.local && !rules.rows.isEmpty { fallback = ProxyMember.direct.id }
            else if groups.count == 1 { fallback = "group:" + groups[0].id }
            else { throw Issue.fallback }
            required = rules.required
        case .global:
            guard let target = plan.globalTarget else { throw Issue.global }
            fallback = target
        case .direct: fallback = ProxyMember.direct.id
        }
        required.insert(fallback)
        var definitionsToKeep = required.union(measurementNodes)

        var independent = [UUID: [Data: String]]()
        var owners = [String: UUID]()
        var edges = [String: [String]]()
        var available = Set<String>()
        var pending = Set<String>()
        var unresolved = Set<String>()
        var invalid = Set<String>()
        var brokenChains = [String: RuleFailure.Reason]()
        var membership = [String: [String]]()
        var pinnedGroups = Set<String>()
        var selections = [String: String]()
        var pools = [String: [String]]()
        var excludedNames = [String: Set<Data>]()
        var compatible = [String: [ConfigurationCatalog.CompatibleMember]]()
        var downloads = [String: String]()
        var health = [String: [String]]()
        var groupInfo = [String: ProxyGroup]()
        func register(_ id: String, owner: UUID) {
            available.insert(id)
            owners[id] = owner
        }
        for source in route.sources {
            independent[source.id] = Dictionary(source.nodes.map { (Data($0.name.utf8), $0.id) }, uniquingKeysWith: { a,_ in a })
            for node in source.ownedNodes { register(node.id, owner: source.id) }
            for id in source.providers.keys { register(id, owner: source.id); pending.insert(id) }
            for id in source.ruleSets.keys { register(id, owner: source.id); pending.insert(id) }
            for (id, target) in source.downloads { downloads[id] = target }
            for (id, targets) in source.dependencies { edges[id] = targets }
        }
        func external(_ owner: UUID, _ name: String) -> String? {
            independent[owner]?[Data(name.utf8)]
        }
        if let personal, personal.revision == library.revision {
            available.formUnion(route.personal.map(\.id))
            for link in library.links {
                let id = PersonalLibrary.key(link.id)
                if let node = external(link.source, link.original) { edges[id] = [node] }
                else { invalid.insert(id) }
            }
            for chain in library.chains {
                let id = PersonalLibrary.key(chain.id)
                func token(_ hop: PersonalLibrary.Hop) -> String? {
                    switch hop {
                    case .group(let group): "group:" + group
                    case .personal(let endpoint): personal.missing.contains(endpoint) ? nil : PersonalLibrary.key(endpoint)
                    case .node(let source, let name): external(source, name)
                    }
                }
                if measurementNodes.contains(id) { available.insert(id) }
                let relays = chain.relays.compactMap(token)
                guard !relays.isEmpty, let exit = token(chain.exit) else {
                    invalid.insert(id)
                    brokenChains[id] = .chain(chain.id, chain.name, entry: relays.isEmpty)
                    continue
                }
                edges[id] = relays + [exit]
            }
            for group in personal.groups {
                let id = "group:" + group.id
                groupInfo[id] = group
                membership[id] = group.members.compactMap { member in
                    guard let source = personal.dynamicOwners[member.id] else { return member.id }
                    return external(source, member.name)
                }
                if membership[id]?.count != group.members.count || personal.invalidGroups.contains(group.id) {
                    invalid.insert(id)
                }
                if personal.unverifiedGroups.contains(group.id) { pending.insert(id); unresolved.insert(id) }
                edges[id] = membership[id]
            }
        }
        // Include only the dependency closures reached through a referenced group.
        let ownersOfRelays = Set(library.chains.compactMap { $0.relay.groupID == nil ? nil : $0.relay.sourceID })
        var groupSources = [(ConfigurationCatalog, ConfigurationCatalog.Preview)]()
        if let active, let preview { groupSources.append((active, preview)) }
        for source in route.sources where source.id != active?.id && ownersOfRelays.contains(source.id) {
            groupSources.append((source, source.preview(in: route.sources, personal: personal)))
        }
        for (active, preview) in groupSources {
            let groups = preview.groups
            let definitions = Dictionary(active.definitions.compactMap { row in
                row.values["id"].map { ($0, row) }
            }, uniquingKeysWith: { a,_ in a })
            for group in groups {
                let id = "group:" + group.id
                register(id, owner: active.id)
                groupInfo[id] = group
                membership[id] = group.members.map(\.id)
                pools[id] = preview.pools[group.id] ?? []
                excludedNames[id] = preview.excludedNames[group.id]
                compatible[id] = preview.compatible[group.id]
                edges[id] = group.members.map(\.id) + (pools[id] ?? [])
                if let hidden = compatible[id]?.filter(\.hidden).map(\.id), !hidden.isEmpty {
                    health[id] = hidden
                }
                if let row = definitions[group.id], let name = row.values["empty-fallback"], !name.isEmpty,
                   active.links.groups[exact: row.title]?.keepOriginal != false {
                    if let node = active.ownedNodes.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) { edges[id]?.append(node.id) }
                    else if !RuleChoices.builtins.contains(name) { invalid.insert(id) }
                }
                if group.pendingProviders || preview.unverified.contains(group.id) { pending.insert(id) }
                if preview.unverified.contains(group.id) { unresolved.insert(id) }
                if preview.invalid.contains(group.id) { invalid.insert(id) }
            }
            if mode == .rule && active.key == route.profile {
                // Keep the owner's switchable groups and definitions without importing other profiles wholesale.
                definitionsToKeep.formUnion(active.ownedNodes.map(\.id))
                definitionsToKeep.formUnion(groups.map { "group:" + $0.id })
                if groups.count < active.definitions.count { throw Issue.configuration }
                // An external pin must still be an independent node, even if the old ID survived an edit.
                for token in active.links.ruleTargets.values where required.contains(token) {
                    guard route.member(token) != nil else { throw Issue.missing }
                }
            }
        }

        var prefix = [EffectiveConfiguration.Personal]()
        var selected = [String: [String]]()
        var visiting = Set<String>()
        func failure(_ rule: PersonalRule, _ reason: RuleFailure.Reason) -> Issue {
            guard rule.id != PersonalRule.blocklistID else { return .library }
            // A member owns its conditions, but only its group can change the shared outbound.
            let row = reason.isOutlet ? (library.rules.parent(of: rule.id) ?? rule) : rule
            return .personal(.init(id: row.id, name: row.name, reason: reason))
        }

        var downloadRoots = [String]()
        func collect(_ root: String, rule: PersonalRule? = nil) throws {
            var stack = [(root, false)]
            while let (id, closing) = stack.popLast() {
                if closing {
                    visiting.remove(id)
                    selected[id] = (edges[id] ?? []) + (health[id] ?? [])
                    if let target = downloads[id] {
                        selected[id]?.append(target)
                        downloadRoots.append(target)
                    }
                    continue
                }
                if id.hasPrefix("builtin:") || selected[id] != nil { continue }
                guard visiting.insert(id).inserted else { throw rule.map { failure($0, .cycle) } ?? Issue.cycle }
                if let group = groupInfo[id] {
                    let chosen = route.selection.selected(group)
                    let poolChoice = route.selection.poolChoice(group)
                    if route.selection.hasPin(group) { pinnedGroups.insert(id) }
                    if let poolChoice {
                        selections[id] = poolChoice
                    } else if group.mode == .select, let chosen, let i = group.members.firstIndex(where: { $0.id == chosen.id }),
                       let ids = membership[id], ids.indices.contains(i) {
                        selections[id] = ids[i]
                    }
                    let unresolved = group.mode == .select && chosen == nil && !pinnedGroups.contains(id)
                    if invalid.contains(id) || (!pending.contains(id) && (group.members.isEmpty || unresolved)) {
                        if let rule {
                            let problem: RuleFailure.GroupProblem
                            if invalid.contains(id) { problem = .members }
                            else if group.members.isEmpty { problem = .empty }
                            else { problem = .selection }
                            throw failure(rule, .group(group.id, group.name, problem))
                        }
                        throw Issue.group(group.name)
                    }
                }
                guard available.contains(id), !invalid.contains(id) else {
                    guard let rule else { throw Issue.missing }
                    throw failure(rule, brokenChains[id] ?? (id == root && !available.contains(id) ? .missingExit : .dependency))
                }
                stack.append((id, true))
                for child in edges[id] ?? [] { stack.append((child, false)) }
                for child in health[id] ?? [] { stack.append((child, false)) }
            }
        }
        // Keep every switchable definition, but follow only known manual
        // choices for execution. Mihomo resolves provider defaults after loading.
        var activeGroups = Set<String>()
        var visited = Set<String>()
        func checkPath(_ root: String, rule: PersonalRule? = nil) throws {
            var stack = [root]
            while let id = stack.popLast() {
                guard visited.insert(id).inserted else { continue }
                guard let group = groupInfo[id] else {
                    stack += edges[id] ?? []
                    continue
                }
                activeGroups.insert(id)
                guard group.mode == .select else { continue }
                if group.pendingProviders && !pinnedGroups.contains(id) { continue }
                if let member = selections[id] {
                    stack.append(member)
                } else if pinnedGroups.contains(id) {
                    if let rule { throw failure(rule, .group(group.id, group.name, .selection)) }
                    throw Issue.group(group.name)
                }
            }
        }
        for rule in plan.personal {
            let target: String?
            switch rule.exit {
            case .defaultProxy?, .configurationGroup?:
                target = rule.exit.flatMap { route.ruleTarget($0, compiling: true) }
            case .direct: target = ProxyMember.direct.id
            case .reject: target = ProxyMember.reject.id
            case .personal(let id):
                let token = PersonalLibrary.key(id)
                target = groupInfo["group:" + token] == nil ? token : "group:" + token
            case .node(let owner, let name): target = external(owner, name)
            case .unassigned: target = EffectiveConfiguration.Personal.otherTraffic
            case nil: target = nil
            }
            guard let target else {
                if case .node(_, let name) = rule.exit { throw failure(rule, .node(name)) }
                throw failure(rule, .missingExit)
            }
            if rule.missingServiceData {
                let missing = (rule.serviceIDs ?? []).filter { !library.services.contains($0) }
                throw failure(rule, .services(missing))
            }
            if let message = rule.issue { throw failure(rule, .condition(message)) }
            if rule.exit != .unassigned {
                try collect(target, rule: rule)
                try checkPath(target, rule: rule)
            }
            prefix.append(.init(id: rule.id, target: target))
        }
        for id in definitionsToKeep.sorted() { try Task.checkCancellation(); try collect(id) }
        // A download can use a group backed by the same pool's cache or fallback.
        // Collect its definition independently of the member dial graph.
        while let target = downloadRoots.popLast() { try collect(target) }
        for id in required.sorted() { try checkPath(id) }
        // The health graph can reach nodes (including dialers) that were
        // never available for DNS or manual measurements in this mode.
        var healthOnly = Set<String>()
        if !health.isEmpty {
            healthOnly = Set(selected.keys)
            var stack = Array(definitionsToKeep) + prefix.map(\.target).filter { $0 != EffectiveConfiguration.Personal.otherTraffic }
            while let id = stack.popLast() {
                if healthOnly.remove(id) != nil { stack += edges[id] ?? [] }
            }
        }
        // A filter may match no nodes today. An update of that source can still
        // change the group, so its revision is part of this snapshot.
        var inputs = Set(selected.keys.compactMap { owners[$0] })
        if let bound { inputs.insert(bound.source) }
        for (active, preview) in groupSources {
            for group in preview.groups where selected["group:" + group.id] != nil {
                guard let options = active.links.groups[exact: group.name], options.keepOriginal else { continue }
                let scope = options.followDefaults ? active.links.defaults : options.custom
                if let scope { inputs.formUnion(scope.owners) }
            }
        }
        for group in library.groups where selected["group:" + PersonalLibrary.key(group.id)] != nil {
            inputs.formUnion(group.memberSources ?? [])
            inputs.formUnion((group.memberNodes ?? []).map(\.source))
        }
        var versions = [UUID: EffectiveConfiguration.SourceVersion]()
        for owner in inputs {
            guard let source = route.sources.first(where: { $0.id == owner }) else { throw Issue.missing }
            versions[owner] = .init(version: source.version, revision: source.revision, digest: source.overrideDigest)
        }
        return EffectiveConfiguration(mode: mode, unresolvedGroups: unresolved.intersection(selected.keys),
                                      personal: prefix, rules: bound, fallback: fallback, dependencies: selected,
                                      members: membership.filter { selected[$0.key] != nil },
                                      pools: pools.filter { selected[$0.key] != nil },
                                      excludedNames: excludedNames.filter { selected[$0.key] != nil },
                                      compatible: compatible.filter { selected[$0.key] != nil }, healthOnly: healthOnly,
                                      activeGroups: activeGroups,
                                      removedChoices: route.selection.removed.filter { selected["group:" + $0.key] != nil },
                                      pinnedGroups: pinnedGroups, selections: selections,
                                      pending: pending.intersection(selected.keys), versions: versions, libraryRevision: library.revision, ruleRevision: library.ruleSet.revision, serviceRevision: library.services.revision)
    }
}
