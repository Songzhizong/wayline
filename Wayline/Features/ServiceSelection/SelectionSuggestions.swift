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

    // A matching rule narrows suggestions only. Never infer a route from a display name.
    private func preferredScope() -> String {
        linkedGroup = nil
        if request.scope != nil { return "scope" }
        if let source = request.source { return source }
        if let id = request.group { linkedGroup = id; return "group" }
        let fallback = model.current != nil ? "active" : "personal"
        guard !model.personal.paused, let host = ServiceSelection.host(target) else { return fallback }
        let matches = ServiceSelection.related(model.personal.value.editableRules, service: service, host: host)
            .filter(\.enabled)
        guard matches.count == 1, let rule = matches.first, rule.applications.isEmpty,
              rule.ports.isEmpty, rule.transport == .any, model.personal.coverage[rule.id] == nil,
              !RuleCoverage.includes(host, in: rule.excludedAddresses ?? []), let exit = rule.exit else { return fallback }
        if let choice = catalog.first(where: { $0.exit == exit }) {
            if case .group(let id, _) = choice.member { linkedGroup = id; return "group" }
            return choice.owner
        }
        if let id = model.global.ruleTarget(exit), model.proxies.groups.contains(where: { $0.id == id }) {
            linkedGroup = id
            return "group"
        }
        return fallback
    }

    func prepareCandidates() {
        selected = []
        scope = preferredScope()
        let pool = choices(in: scope)
        if pool.isEmpty && scope == "personal" { scope = "all" }
        add(suggestions(from: pool, more: false))
        automatic = !selected.isEmpty
    }

    func suggestions(from pool: [SelectionChoice], more: Bool) -> [SelectionChoice] {
        let previous = model.checks.results[target.id]
        let failed = !model.checks.stale.contains(target.id) && previous?.state != .normal && previous != nil
        let eligible = additions(pool.filter { !$0.reference && $0.exit != nil && $0.member != .direct })
        let originalKey = failed ? catalog.first(where: { $0.id == original })?.key : nil
        var measured = [(choice: SelectionChoice, delay: Int)]()
        var untested = [SelectionChoice]()
        for choice in eligible {
            if choice.key == originalKey && (more || eligible.count > 1) { continue }
            if let ms = delay(choice.id) { measured.append((choice, ms)) }
            else if !normalDelay(choice.id) || !model.nodes.needsRetry(choice.id) { untested.append(choice) }
        }
        let ranked = measured.sorted { $0.delay < $1.delay }.map(\.choice)
        var result = [SelectionChoice]()
        var regions = Set<String>()
        func take(_ list: [SelectionChoice], spread: Bool) {
            guard result.count < 5 else { return }
            var deferred = [SelectionChoice]()
            for item in list {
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
        guard !running, !request.quick, !fixed.isEmpty else { return [] }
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
