import Foundation
import WaylineDomain

extension ApplicationEvent {
    /// Derive events only after the library has been validated and committed.
    public static func ruleChanges(from old: [PersonalRule], to next: [PersonalRule]) -> [(ApplicationEvent, UUID?)] {
        // Include member IDs without projecting group toggles or exits onto every child.
        let old = old.flatMap { [$0] + ($0.groupedRules ?? []) }
        let next = next.flatMap { [$0] + ($0.groupedRules ?? []) }
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let kept = Set(next.map(\.id))
        var changes = [(ApplicationEvent, UUID?)]()
        for row in old where !kept.contains(row.id) { changes.append((.ruleDeleted, row.id)) }
        for row in next {
            guard let before = previous[row.id] else { changes.append((.ruleAdded, row.id)); continue }
            guard row != before else { continue }
            let start = changes.count
            if before.enabled != row.enabled { changes.append((row.enabled ? .ruleEnabled : .ruleDisabled, row.id)) }
            if before.exit != row.exit { changes.append((.ruleExit, row.id)) }
            if before.applications != row.applications || before.addresses != row.addresses ||
                before.ports != row.ports || before.transport != row.transport {
                changes.append((.ruleConditions, row.id))
            }
            if (changes.count == start && !row.isGroup) || before.name != row.name {
                changes.append((.ruleChanged, row.id))
            }
        }
        if old.map(\.id).filter(kept.contains) != next.map(\.id).filter({ previous[$0] != nil }) {
            changes.append((.rulesReordered, nil))
        }
        return changes
    }

    public static func proxyChange(_ change: PersonalLibrary.Change, from old: PersonalLibrary,
                                   to next: PersonalLibrary) -> (ApplicationEvent, UUID?) {
        switch change {
        case .remove(let id):
            if old.groups.contains(where: { $0.id == id }) { return (.groupRemoved, id) }
            if old.links.contains(where: { $0.id == id }) { return (.linkRemoved, id) }
            if old.chains.contains(where: { $0.id == id }) { return (.chainRemoved, id) }
            return (.serverRemoved, id)
        case .link(let value): return (old.links.contains { $0.id == value.id } ? .linkEdited : .linkAdded, value.id)
        case .rebind(let value): return (.linkRebound, value.id)
        case .chain(let value): return (old.chains.contains { $0.id == value.id } ? .chainEdited : .chainAdded, value.id)
        case .resource:
            for (before, after, group) in [(old.servers, next.servers, false), (old.groups, next.groups, true)] {
                let originals = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
                if let added = after.first(where: { originals[$0.id] == nil }) {
                    return (group ? .groupAdded : .serverAdded, added.id)
                }
                if let changed = after.first(where: {
                    originals[$0.id]?.yaml != $0.yaml || originals[$0.id]?.preferences != $0.preferences || originals[$0.id]?.memberSources != $0.memberSources ||
                    originals[$0.id]?.memberNodes != $0.memberNodes || originals[$0.id]?.followGlobalTest != $0.followGlobalTest
                }) { return (group ? .groupEdited : .serverEdited, changed.id) }
            }
            return (.proxySaved, nil)
        }
    }
}

extension SettingsReport {
    public func logReasons(_ level: SettingsDiagnostic.Level) -> [LogReason] {
        var reasons = [LogReason]()
        for row in rows where row.level == level {
            let reason: LogReason = switch row.id {
            case .storage: .storage
            case .ports, .binding, .listeners: .port
            case .credentials, .authentication: .credentials
            case .interface, .detection, .services: .interface
            case .protocols, .bypass, .tun, .ipv6, .routes, .ranges, .excludedBypass: .capture
            case .startup: .launch
            default: .settings
            }
            if !reasons.contains(reason) { reasons.append(reason) }
        }
        if level == .error && !parameterIssues.isEmpty && !reasons.contains(.settings) { reasons.append(.settings) }
        return reasons
    }
}
