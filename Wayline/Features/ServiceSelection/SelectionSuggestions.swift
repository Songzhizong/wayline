import Foundation
import WaylineApplication
import WaylineDomain

extension SelectionSession {
    var recent: [String] {
        guard let group, group.mode == .select else { return [] }
        return model.proxies.recentChoices(in: group.id).compactMap { entry in
            group.member(id: entry.id).flatMap { model.globalID(for: $0) }
        }
    }

    func ordered(_ ids: [String]) -> [SelectionChoice] {
        let byID = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.compactMap { byID[$0] }
    }

    func choices(in scope: String, browsing: String? = nil) -> [SelectionChoice] {
        switch scope {
        case "active":
            let key = model.current?.key
            return catalog.filter { $0.owner == key || $0.owner == "personal" }
        case "scope": return ordered(initialIDs ?? [])
        case "group", "inside":
            let source = scope == "group" ? group : model.proxies.groups.first { $0.id == browsing }
            return ordered(source?.members.compactMap { model.globalID(for: $0) } ?? [])
        case "recent": return ordered(recent)
        case "stars": return catalog.filter { model.nodes.favorites.contains($0.id) }
        case "nodes": return catalog.filter { !$0.reference }
        case "all": return catalog
        default: return catalog.filter { $0.owner == scope }
        }
    }

    var explicitScope: Bool { request.scope != nil || request.source != nil || request.group != nil }
    private var defaultScope: String { model.current == nil ? "personal" : "active" }

    // A matching rule narrows suggestions only. Never infer a route from a display name.
    private func preferredScope() -> String {
        linkedGroup = nil
        if request.scope != nil { return "scope" }
        if let source = request.source { return source }
        if let id = request.group { linkedGroup = id; return "group" }
        guard !model.personal.paused, let host = ServiceSelection.host(target) else { return defaultScope }
        let matches = ServiceSelection.related(model.personal.value.editableRules, service: service, host: host)
            .filter(\.enabled)
        guard matches.count == 1, let rule = matches.first, rule.applications.isEmpty,
              rule.ports.isEmpty, rule.transport == .any, model.personal.coverage[rule.id] == nil,
              !RuleCoverage.includes(host, in: rule.excludedAddresses ?? []), let exit = rule.exit else { return defaultScope }
        if let choice = catalog.first(where: { $0.exit == exit }) {
            if case .group(let id, _) = choice.member { linkedGroup = id; return "group" }
            return choice.owner
        }
        if let id = model.global.ruleTarget(exit), model.proxies.groups.contains(where: { $0.id == id }) {
            linkedGroup = id
            return "group"
        }
        return defaultScope
    }

    func prepareCandidates() {
        selected = []
        scope = preferredScope()
        selected = suggestions(from: choices(in: scope), more: false)
        if selected.isEmpty && !explicitScope && scope != defaultScope {
            linkedGroup = nil
            scope = defaultScope
            selected = suggestions(from: choices(in: scope), more: false)
        }
        // With no active resources, allow browsing other sources without selecting them.
        if !explicitScope && scope == "personal" && choices(in: scope).isEmpty { scope = "all" }
        automatic = true
    }

    // Preserve the measured reference when the same path also has an untested alias.
    func rankedByDelay(_ pool: [SelectionChoice]) -> [SelectionChoice] {
        let measured = pool.compactMap { item -> (SelectionChoice, Int)? in
            guard !item.reference, item.reason == nil, let ms = delay(item.id) else { return nil }
            return (item, ms)
        }
        var seen = Set<String>()
        return measured.sorted { $0.1 < $1.1 }.map(\.0).filter { seen.insert($0.key).inserted }
    }

    func suggestions(from pool: [SelectionChoice], more: Bool) -> [SelectionChoice] {
        let previous = model.checks.results[target.id]
        let failed = !model.checks.stale.contains(target.id) && previous?.state != .normal && previous != nil
        let originalKey = failed ? catalog.first(where: { $0.id == original })?.key : nil
        var used = Set(selected.map(\.key))
        var eligible = pool.filter { !$0.reference && $0.exit != nil && $0.reason == nil && !used.contains($0.key) }
        if let originalKey, more || eligible.contains(where: { $0.key != originalKey }) {
            eligible.removeAll { $0.key == originalKey }
        }
        let ranked = rankedByDelay(eligible)
        var result = [SelectionChoice]()
        var regions = Set<String>()
        func take(_ list: [SelectionChoice], spread: Bool) {
            guard result.count < 5 else { return }
            var deferred = [SelectionChoice]()
            for item in list where used.insert(item.key).inserted {
                if spread {
                    let region = MemberIdentity(item.member, personal: model.personal).region ?? .unknown
                    if !regions.insert(region.regionLabel).inserted { deferred.append(item); continue }
                }
                result.append(item)
                if result.count == 5 { return }
            }
            result += deferred.prefix(5 - result.count)
        }
        take(ranked, spread: more)
        if result.count < 5 {
            let untested = eligible.filter { !used.contains($0.key) && (!normalDelay($0.id) || !model.nodes.needsRetry($0.id)) }
            let history = recent
            let favorites = model.nodes.favorites
            let preferred = untested.filter { favorites.contains($0.id) }
            let others = untested.filter { !favorites.contains($0.id) }
            let byID = Dictionary(uniqueKeysWithValues: others.map { ($0.id, $0) })
            let recentIDs = Set(history)
            let priority = preferred + history.compactMap { byID[$0] }
            let rest = others.filter { !recentIDs.contains($0.id) }
            if more { take(priority + rest, spread: true) }
            else { take(priority, spread: false); take(rest, spread: true) }
        }
        return result
    }

    var nextChoices: [SelectionChoice] {
        guard !running, !request.quick else { return [] }
        // Retesting only a reference must not change the last candidate batch's rate limit.
        let tested = fixed.filter { $0.result != nil }
        guard let latest = tested.max(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }),
              tested.contains(where: { $0.batch == latest.batch && $0.result?.code != 429 }) else { return [] }
        let pool = filteredIDs.map { ids in catalog.filter { ids.contains($0.id) } } ?? choices(in: scope)
        return suggestions(from: pool, more: true)
    }

    func appendNext() {
        guard ready else { return }
        let next = nextChoices
        guard !next.isEmpty else { return }
        add(next)
        requestRun(next.map(\.id))
    }
}
