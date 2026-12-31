import Foundation
import WaylineDomain

/// The same personal definitions are evaluated against both source revisions.
/// Live status is derived again after a repair, without changing the saved event.
public struct SubscriptionImpactContext: Sendable {
    let library: PersonalLibrary
    let document: SourceDocument?
    let sources: [ConfigurationCatalog]
    let favorites: Set<String>
    let profile: String
    let state: SessionState
    let paused, global, unavailable: Bool

    public init(library: PersonalLibrary = .init(), document: SourceDocument? = nil,
                sources: [ConfigurationCatalog] = [], favorites: Set<String> = [],
                profile: String = "", state: SessionState = .init(), paused: Bool = false,
                global: Bool = false, unavailable: Bool = false) {
        self.library = library
        self.document = document
        self.sources = sources
        self.favorites = favorites
        self.profile = profile
        self.state = state
        self.paused = paused
        self.global = global
        self.unavailable = unavailable
    }

    public func current() async -> SubscriptionImpactIndex { SubscriptionImpactIndex(self, replacing: nil) }

    func analyze(_ update: SubscriptionDownload) async -> SubscriptionDownload {
        guard let pair = update.comparison, var change = update.change else { return update }
        let old = SubscriptionImpactIndex(self, replacing: pair.before)
        let new = SubscriptionImpactIndex(self, replacing: pair.after)
        change.impacts = new.impacts(from: old, source: pair.after, change: change)
        change.unverified = change.unverified || unavailable || change.sections.contains { $0.total > $0.items.count }
        var result = update
        if !update.removedResources.isEmpty {
            result.dependencies = old.consumers(ofAny: update.removedResources)
        }
        if let failure = new.sourceReferenceIssue, failure != old.sourceReferenceIssue {
            result.mergeFailure = result.mergeFailure ?? failure
        }
        result.change = change
        result.comparison = nil
        return result
    }
}

public struct SubscriptionImpactIndex: Sendable {
    private typealias Step = SubscriptionImpact.Step
    private struct Object: Sendable {
        let step: Step
        var edges: [String]
        var broken = false
        var pending = false
        var inactive = false
        var report = true
        var activeRules: Int?
    }
    private var objects = [String:Object]()
    private var resources = [String:Step]()
    fileprivate var sourceReferenceIssue: String?
    private let favorites: Set<String>
    private let unavailable: Bool

    fileprivate init(_ input: SubscriptionImpactContext, replacing source: ConfigurationCatalog?) {
        favorites = input.favorites
        unavailable = input.unavailable
        var all = input.sources.filter { $0.id != source?.id }
        if let source { all.append(source) }
        let library = input.library
        let available = all.filter { !$0.blocked }
        let external = Dictionary(uniqueKeysWithValues: available.map { catalog in
            (catalog.id, catalog.nodes.enumerated().map { index, node in
                SourceRow(id: index, title: node.name, type: node.transport, detail: "", values: [:], yaml: "")
            })
        })
        let personal = input.document.map { PersonalCatalog(library, document: $0, external: external) }
        if let source, !source.links.groups.isEmpty || !source.links.ruleSets.isEmpty || !source.links.ruleTargets.isEmpty {
            sourceReferenceIssue = ConfigurationCatalog.referenceIssues(in: available, personal: personal)[source.id]
        }
        var nodes = [UUID:[Data:String]]()
        for catalog in all {
            let key = "source:" + catalog.key
            objects[key] = Object(step: .init(key, catalog.label, kind: .source, owner: catalog.id),
                                  edges: [], broken: catalog.blocked)
            guard !catalog.blocked else { continue }
            for node in catalog.ownedNodes {
                resources[node.id] = Step(node.id, node.name)
                if input.favorites.contains(node.id) {
                    let id = "favorite:" + node.id
                    objects[id] = Object(step: .init(id, node.name, kind: .favorite), edges: [node.id])
                }
            }
            for node in catalog.nodes { nodes[catalog.id, default: [:]][Data(node.name.utf8)] = node.id }
            for (id, name) in catalog.providers.merging(catalog.ruleSets, uniquingKeysWith: { a, _ in a }) {
                resources[id] = Step(id, name)
            }
        }
        func node(_ source: UUID, _ name: String) -> String? { nodes[source]?[Data(name.utf8)] }
        func hop(_ ref: PersonalLibrary.Hop) -> String? {
            switch ref {
            case .group(let id): return "group:" + id
            case .node(let owner, let name): return node(owner, name)
            case .personal(let id):
                if let link = library.links.first(where: { $0.id == id }), node(link.source, link.original) == nil { return nil }
                return PersonalLibrary.key(id)
            }
        }
        for link in library.links {
            let id = PersonalLibrary.key(link.id)
            let target = node(link.source, link.original)
            objects[id] = Object(step: .init(id, link.name, kind: .link, owner: link.id),
                                 edges: [target].compactMap { $0 }, broken: target == nil)
        }
        for chain in library.chains {
            let id = PersonalLibrary.key(chain.id)
            let relays = chain.relays.compactMap(hop)
            let exit = hop(chain.exit)
            objects[id] = Object(step: .init(id, chain.name, kind: .chain, owner: chain.id),
                edges: relays + [exit].compactMap { $0 }, broken: exit == nil || relays.isEmpty)
        }
        var personalGroups = Set<UUID>()
        if let personal {
            let pins = ProxySelection(profile: input.profile, groups: personal.groups, state: input.state)
            for (entry, group) in zip(library.groups, personal.groups) {
                personalGroups.insert(entry.id)
                let id = "group:" + group.id
                let members = group.members.compactMap { member -> String? in
                    if let owner = personal.dynamicOwners[member.id] { return node(owner, member.name) }
                    return member.id
                }
                let pending = personal.unverifiedGroups.contains(group.id)
                objects[id] = Object(step: .init(id, group.name, kind: .group, owner: entry.id),
                    edges: members, broken: personal.invalidGroups.contains(group.id) || pins.lostPin(group) ||
                        (!pending && (members.isEmpty || (group.mode == .select && pins.selected(group) == nil))), pending: pending)
            }
        }
        var current = [ProxyGroup]()
        for catalog in available {
            let preview = catalog.preview(in: all, personal: personal)
            if catalog.key == input.profile { current = preview.groups }
            let pins = ProxySelection(profile: catalog.key, groups: preview.groups, state: input.state).reconciling(all)
            for group in preview.groups {
                let key = "group:" + group.id
                let adjusted = catalog.links.groups[exact: group.name] != nil
                let pending = preview.unverified.contains(group.id) || group.pendingProviders
                let members = group.members.map(\.id)
                objects[key] = Object(step: .init(key, group.name, kind: .membership, owner: catalog.id),
                    edges: members + (preview.pools[group.id] ?? []),
                    broken: pins.lostPin(group) || preview.invalid.contains(group.id) ||
                        (!pending && (members.isEmpty || (group.mode == .select && pins.selected(group) == nil))),
                    pending: pending, report: adjusted || pins.hasPin(group) || pins.removed[group.id] != nil)
                resources[group.id] = Step(group.id, group.name)
            }
            let bindings = Array(catalog.links.ruleTargets.values) + Array(catalog.links.ruleSets.values)
            let key = "source:" + catalog.key
            objects[key]?.edges = bindings
            objects[key]?.broken = bindings.contains { token in
                !token.hasPrefix("builtin:") && !token.hasPrefix("personal:") && !token.hasPrefix("group:") && resources[token] == nil
            }
        }

        let selection = ProxySelection(profile: input.profile, groups: current + (personal?.groups ?? []), state: input.state)
        let route = GlobalRoute(selection: selection, sources: all, library: personal,
                                primary: available.first { $0.key == input.profile }?.defaultOutlet,
                                pin: input.state.globalExits?[input.profile])
        if let target = route.pin {
            objects["global"] = Object(step: .init("global", "", kind: .global), edges: [target],
                broken: route.result == .missing, pending: route.result == .pending, inactive: !input.global)
        }
        for rule in library.rules.exitOwners {
            let id = "rule:" + rule.id.uuidString
            let count = rule.isGroup ? rule.followingMembers.count(where: \.enabled) : 1
            var inactive = !rule.enabled || count == 0 || input.paused
            let target: String?
            switch rule.exit {
            case .personal(let ref):
                target = (personalGroups.contains(ref) ? "group:" : "") + PersonalLibrary.key(ref)
            case .node(let owner, let name): target = node(owner, name)
            case .configurationGroup(let owner, let name):
                inactive = inactive || owner.uuidString != input.profile
                target = all.first { $0.id == owner }?.definitions.first { $0.title.utf8.elementsEqual(name.utf8) }
                    .flatMap { $0.values["id"].map { "group:" + $0 } }
            case .defaultProxy: target = route.automatic
            default: continue
            }
            objects[id] = Object(step: .init(id, rule.name, kind: rule.isGroup ? .ruleGroup : .rule, owner: rule.id),
                edges: [target].compactMap { $0 }, broken: target == nil, inactive: inactive,
                activeRules: rule.isGroup ? count : nil)
        }
        // Propagate through nested groups too. Unavailable fallback relays are already
        // absent from the chain's effective edges and cannot break a surviving route.
        var parents = [String:[String]]()
        for (id, object) in objects {
            for edge in object.edges where objects[edge] != nil { parents[edge, default: []].append(id) }
        }
        for flag in [\Object.broken, \Object.pending] {
            var stack = objects.compactMap { $0.value[keyPath: flag] ? $0.key : nil }
            while let key = stack.popLast() {
                for parent in parents[key] ?? [] where objects[parent]?[keyPath: flag] == false {
                    objects[parent]?[keyPath: flag] = true
                    stack.append(parent)
                }
            }
        }
    }

    /// Personal consumers are shown separately from the original document's direct references.
    public func consumers(of token: String) -> [SubscriptionImpact.Step] {
        consumers(ofAny: [token], includeGroups: false)
    }

    fileprivate func consumers(ofAny tokens: Set<String>, includeGroups: Bool = true) -> [SubscriptionImpact.Step] {
        objects.values.compactMap { object -> SubscriptionImpact.Step? in
            guard object.report, object.step.kind != .favorite, object.edges.contains(where: {
                tokens.contains($0) || (includeGroups && $0.hasPrefix("group:") && tokens.contains(String($0.dropFirst(6))))
            }) else { return nil }
            return object.step
        }.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func adjustment(for token: String) -> SubscriptionImpact.Step? {
        guard let object = objects[token], object.step.kind == .membership else { return nil }
        return object.step
    }

    public func name(for token: String) -> String? { objects[token]?.step.name ?? resources[token]?.name }

    private func paths(_ start: String, to targets: Set<String>) -> [[Step]] {
        guard let subject = objects[start] else { return [] }
        var paths = [[Step]]()
        var visited: Set<String> = [start]
        var queue = [[subject.step]]
        var i = 0
        while i < queue.count {
            let path = queue[i]
            i += 1
            guard let last = path.last, let object = objects[last.id] else { continue }
            for token in object.edges where visited.insert(token).inserted {
                if let next = objects[token] { queue.append(path + [next.step]) }
                let raw = token.hasPrefix("group:") ? String(token.dropFirst(6)) : token
                if targets.contains(raw), let resource = resources[raw] { paths.append(path + [resource]) }
            }
        }
        return paths
    }

    fileprivate func impacts(from old: Self, source: ConfigurationCatalog, change: SubscriptionChange) -> [SubscriptionImpact] {
        var targets = Set(change.sections.filter { $0.kind != .rules }.flatMap { $0.items.map(\.id) })
        // Include dropped effective members even if their declarations are outside the retained page.
        for key in old.resources.keys where key.hasPrefix(source.key + ":") && resources[key] == nil { targets.insert(key) }
        var output = [SubscriptionImpact]()
        for (id, before) in old.objects where before.report {
            let after = objects[id]
            let blocked = before.step.kind == .source && before.step.owner == source.id && before.broken != source.blocked
            let oldPaths = old.paths(id, to: targets)
            let newPaths = paths(id, to: targets)
            let newIDs = Set(newPaths.compactMap { $0.last?.id })
            let lost = oldPaths.filter { path in path.last.map { !newIDs.contains($0.id) } ?? false }
            let group = before.step.kind == .group || before.step.kind == .membership
            let missingGroup = group && after == nil
            let changedGroup = group && before.edges != after?.edges
            let newlyBroken = !before.broken && (after?.broken == true || missingGroup)
            let restored = before.broken && after?.broken == false
            guard blocked || !oldPaths.isEmpty || !newPaths.isEmpty || changedGroup || newlyBroken || restored else { continue }
            if before.broken && !restored && !blocked { continue }
            let severity: SubscriptionImpact.Severity
            let reason: SubscriptionImpact.Reason
            let inactive = before.inactive
            if inactive { severity = .information; reason = .inactive }
            else if restored { severity = .information; reason = .restored }
            else if before.step.kind == .favorite && after == nil { severity = .attention; reason = .favorite }
            else if blocked && source.blocked { severity = .action; reason = .blocked }
            else if newlyBroken { severity = .action; reason = group ? .empty : .missing }
            else if after?.pending == true { severity = .information; reason = .unverified }
            else if !lost.isEmpty || (group && (after?.edges.count ?? 0) < before.edges.count) {
                severity = .attention; reason = .fewer
            } else { severity = .information; reason = .changed }
            let path = lost.first ?? oldPaths.first ?? newPaths.first ?? [before.step]
            let causes = (lost.isEmpty ? oldPaths + newPaths : lost).compactMap { $0.last?.id }
            output.append(.init(subject: before.step, severity: severity, reason: reason, path: path,
                causes: Array(Set(causes)).sorted(), remaining: group ? after?.edges.count : nil,
                activeRules: before.activeRules))
        }
        for (id, now) in objects where now.step.kind == .favorite && old.objects[id] == nil {
            guard let token = now.edges.first, let node = resources[token], targets.contains(token) else { continue }
            output.append(.init(subject: now.step, severity: .information, reason: .restored,
                                path: [now.step, node], causes: [token], remaining: nil, activeRules: nil))
        }
        return output.sorted {
            if $0.severity != $1.severity { return $0.severity.rawValue < $1.severity.rawValue }
            return $0.id < $1.id
        }
    }

    public func status(_ impact: SubscriptionImpact) -> SubscriptionImpact.Status {
        guard !unavailable else { return .unknown }
        guard let now = objects[impact.id] else {
            if impact.subject.kind == .favorite {
                return impact.causes.contains(where: favorites.contains) ? .attention : .resolved
            }
            if impact.subject.kind == .membership { return .broken }
            return .resolved
        }
        if now.inactive { return .inactive }
        if now.broken { return .broken }
        if now.pending { return .unknown }
        if impact.severity == .information && impact.reason != .inactive {
            return impact.reason == .restored ? .restored : .information
        }
        if impact.reason == .blocked { return .restored }
        let matches = paths(impact.id, to: Set(impact.causes))
        if !matches.isEmpty && matches.count == impact.causes.count { return .restored }
        if impact.severity == .attention && (impact.remaining == nil || now.edges.count <= (impact.remaining ?? 0)) {
            return .attention
        }
        return .resolved
    }
}
