import Foundation
import WaylineDomain

/// A configuration-scoped read model. Only the mock adapter treats a saved choice as applied.
public struct ProxySelection: Sendable {
    public let groups: [ProxyGroup]
    private let history: [String: [String: [SessionState.RecentChoice]]]
    private var choices: [String: String]
    public let profile: String

    public init(profile: String, groups: [ProxyGroup], state: SessionState) {
        self.groups = groups
        self.profile = profile
        var selection = state.mockSelections[profile] ?? [:]
        for (owner, pins) in state.mockSelections where owner != profile && UUID(uuidString: owner) != nil {
            for (id, pin) in pins where id.hasPrefix(owner + ":") { selection[id] = pin }
        }
        for (id, member) in state.mockSelections["personal"] ?? [:] where id.hasPrefix("personal:") {
            selection[id] = member
        }
        choices = selection
        history = state.recentChoices ?? [:]
    }

    public func scope(for id: String) -> String {
        id.hasPrefix("personal:") ? "personal" : profile
    }

    public func recentChoices(in id: String) -> [SessionState.RecentChoice] {
        history[scope(for: id)]?[id] ?? []
    }

    public func clearHistory(in id: String, state: inout SessionState) {
        guard isCurrent(state) else { return }
        state.recentChoices?[scope(for: id)]?[id] = nil
    }

    private(set) var removed = [String: String]()

    func reconciling(_ sources: [ConfigurationCatalog]) -> Self {
        var result = self
        for group in groups where group.id.hasPrefix(profile + ":") && lostPin(group) {
            guard let id = choices[group.id], sources.contains(where: { $0.confirmsDeletion(id) }) else { continue }
            result.removed[group.id] = id
            result.choices[group.id] = nil
        }
        return result
    }

    public func clearRemoved(_ removed: [String: String], state: inout SessionState) {
        guard isCurrent(state) else { return }
        for (group, choice) in removed where group.hasPrefix(profile + ":") && state.mockSelections[profile]?[group] == choice {
            state.mockSelections[profile]?[group] = nil
        }
    }

    func hasPin(_ group: ProxyGroup) -> Bool {
        group.mode == .select && choices[group.id] != nil
    }

    func poolChoice(_ group: ProxyGroup) -> String? {
        guard group.pendingProviders, group.mode == .select, let id = choices[group.id],
              id.hasPrefix("wl_pick_") || id.contains(":member:") && id.hasSuffix(":group:group:" + group.id) else { return nil }
        return id
    }

    public func lostPin(_ group: ProxyGroup) -> Bool {
        guard hasPin(group), let saved = choices[group.id] else { return false }
        guard let match = group.member(id: saved) else { return true }
        return group.shadowedIDs.contains(match.id)
    }

    public func selected(_ group: ProxyGroup) -> ProxyMember? {
        if group.liveSelection { return group.currentID.flatMap(group.member(id:)) }
        // Never silently switch a pinned personal exit to a same-named member or DIRECT.
        if group.mode == .select, let saved = choices[group.id] {
            guard let match = group.member(id: saved), !group.shadowedIDs.contains(match.id) else { return nil }
            return match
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

    public func canChoose(_ memberID: String, in id: String, state: SessionState) -> Bool {
        guard isCurrent(state), let group = groups.first(where: { $0.id == id }) else { return false }
        return group.mode == .select && !group.shadowedIDs.contains(memberID) && group.member(id: memberID) != nil
    }

    /// Commit only a manual selection, after runtime verification if the core is running.
    public func choose(_ memberID: String, in id: String, state: inout SessionState) {
        guard canChoose(memberID, in: id, state: state) else { return }
        let scope = scope(for: id)
        state.mockSelections[scope, default: [:]][id] = memberID
        var recent = state.recentChoices?[scope]?[id] ?? []
        recent.removeAll { $0.id == memberID || (memberID.hasPrefix("wl_pick_") && memberID.hasPrefix($0.id + ".")) }
        recent.insert(.init(id: memberID, selectedAt: .now), at: 0)
        if state.recentChoices == nil { state.recentChoices = [:] }
        state.recentChoices?[scope, default: [:]][id] = Array(recent.prefix(10))
    }
}
