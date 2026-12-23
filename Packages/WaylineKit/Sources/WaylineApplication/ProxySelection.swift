import Foundation
import WaylineDomain

/// A configuration-scoped read model. Only the mock adapter treats a saved choice as applied.
public struct ProxySelection: Sendable {
    public let groups: [ProxyGroup]
    public let favorites: [ProxyGroup]
    private let choices: [String: String]
    public let profile: String

    public init(profile: String, groups: [ProxyGroup], state: SessionState, initialFavorites: [String] = []) {
        self.groups = groups
        self.profile = profile
        var selection = state.mockSelections[profile] ?? [:]
        for (id, member) in state.mockSelections["personal"] ?? [:] where id.hasPrefix("personal:") {
            selection[id] = member
        }
        choices = selection
        var seen = Set<String>()
        let local = state.mockGroupFavorites?[profile] ?? initialFavorites
        let shared = state.mockGroupFavorites?["personal"] ?? []
        var sharedOrder = shared.makeIterator()
        let ids = local.compactMap { id in id.hasPrefix("personal:") ? sharedOrder.next() : id } + shared
        favorites = ids.filter { seen.insert($0).inserted }.compactMap { id in groups.first { $0.id == id } }
    }

    /// The main shortcut stays first without changing the user's favorite order.
    public func shortcuts(primary: String) -> [ProxyGroup] {
        groups.filter { $0.id == primary } + favorites.filter { $0.id != primary }
    }

    public func moving(_ id: String, to target: String) -> [String]? {
        var ids = favorites.map(\.id)
        guard let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: target), from != to else { return nil }
        ids.remove(at: from)
        ids.insert(id, at: to)
        return ids
    }

    func hasPin(_ group: ProxyGroup) -> Bool {
        group.mode == .select && choices[group.id] != nil
    }

    func lostPin(_ group: ProxyGroup) -> Bool {
        hasPin(group) && selected(group) == nil
    }

    public func selected(_ group: ProxyGroup) -> ProxyMember? {
        // Never silently switch a pinned personal exit to a same-named member or DIRECT.
        if group.mode == .select, let saved = choices[group.id] {
            return group.member(id: saved)
        }
        return group.selection(preferred: choices[group.id])
    }

    public func selectionLabel(_ group: ProxyGroup) -> String {
        if let member = selected(group) { return group.displayName(member) }
        if group.pendingProviders && group.members.isEmpty { return String(localized: "集合待加载", table: "Proxies") }
        if group.mode == .select {
            return group.members.isEmpty ? String(localized: "暂无可用成员", table: "Proxies") : String(localized: "请重新选择", table: "Proxies")
        }
        return NSLocalizedString(group.mode.rawValue, comment: "")
    }

    public func resolved(_ id: String) -> ProxyMember? {
        var next = id
        var visited = Set<String>()
        while visited.insert(next).inserted, let group = groups.first(where: { $0.id == next }),
              let member = selected(group) {
            if case .group(let child, _) = member { next = child } else { return member }
        }
        return nil
    }

    private func isCurrent(_ state: SessionState) -> Bool {
        // Before the first import the persisted value can still be a sample profile.
        state.mockProfile == profile || (profile.isEmpty && UUID(uuidString: state.mockProfile) == nil)
    }

    public func choose(_ memberID: String, in id: String, state: inout SessionState) {
        guard isCurrent(state), let group = groups.first(where: { $0.id == id }),
              group.mode == .select, group.member(id: memberID) != nil else { return }
        state.mockSelections[id.hasPrefix("personal:") ? "personal" : profile, default: [:]][id] = memberID
    }

    public func saveFavorites(_ ids: [String], state: inout SessionState) {
        guard isCurrent(state) else { return }
        let valid = Set(groups.map(\.id))
        var seen = Set<String>()
        if state.mockGroupFavorites == nil { state.mockGroupFavorites = [:] }
        let ordered = ids.filter { valid.contains($0) && seen.insert($0).inserted }
        var shared = ordered.filter { $0.hasPrefix("personal:") }
        // A pending or locked personal library is absent from this snapshot.
        shared += (state.mockGroupFavorites?["personal"] ?? []).filter { !valid.contains($0) }
        state.mockGroupFavorites?[profile] = ordered
        state.mockGroupFavorites?["personal"] = shared
    }
}
