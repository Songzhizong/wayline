import Foundation
import WaylineDomain

/// Destinations refer to the final visible position in the unfiltered list.
enum RuleMove {
    case first, previous, next, last, target(UUID)

    func apply(to rows: [PersonalRule], id: UUID) -> [PersonalRule]? {
        if let owner = rows.parent(of: id),
           let i = rows.firstIndex(where: { $0.id == owner.id }) {
            guard let moved = apply(to: owner.members, id: id) else { return nil }
            var result = rows
            result[i].members = moved
            return result
        }
        guard let from = rows.firstIndex(where: { $0.id == id }) else { return nil }
        let first = rows.first?.supportsQuickBlock == true ? 1 : 0
        guard from >= first else { return nil }
        let to: Int
        switch self {
        case .first: to = first
        case .previous: to = from - 1
        case .next: to = from + 1
        case .last: to = rows.count - 1
        case .target(let target):
            guard let index = rows.firstIndex(where: { $0.id == target }) else { return nil }
            to = index
        }
        guard to >= first, rows.indices.contains(to), from != to else { return nil }
        var result = rows
        result.insert(result.remove(at: from), at: to)
        return result
    }
}

/// Only the item being edited enters the input field. Unrelated scopes and bundle IDs stay intact.
enum RuleCondition {
    case application(Int?), address(Int?), exclusion(Int?)

    var title: String {
        switch self {
        case .application(let index): index == nil ? String(localized: "添加应用程序", table: "Rules") : String(localized: "编辑应用程序", table: "Rules")
        case .exclusion(let index): index == nil ? String(localized: "添加排除地址", table: "Rules") : String(localized: "编辑排除地址", table: "Rules")
        case .address(let index): index == nil ? String(localized: "添加目标地址", table: "Rules") : String(localized: "编辑目标地址", table: "Rules")
        }
    }

    func draft(in rule: PersonalRule) throws -> PersonalRule {
        var draft = PersonalRule()
        switch self {
        case .application(let index?):
            guard rule.applications.indices.contains(index) else { throw SourceIssue.stale }
            let app = rule.applications[index]
            try draft.addApplication(app, identifier: rule.bundleIdentifiers?[app.value])
        case .exclusion(let index?):
            guard let excluded = rule.excludedAddresses, excluded.indices.contains(index) else { throw SourceIssue.stale }
            draft.addresses = [excluded[index]]
        case .address(let index?):
            guard rule.addresses.indices.contains(index) else { throw SourceIssue.stale }
            draft.addresses = [rule.addresses[index]]
        default: break
        }
        return draft
    }

    func replacing(in rule: PersonalRule, with draft: PersonalRule?) throws -> PersonalRule {
        var result = rule
        switch self {
        case .application(let index):
            if let draft, draft.applications.isEmpty { throw SourceIssue.invalid(String(localized: "请选择或输入应用程序。", table: "Rules")) }
            if let index, !rule.applications.indices.contains(index) { throw SourceIssue.stale }
            // Preserve sibling order within each scope, including after a single-item edit.
            var values = rule.applications
            if let index { values.remove(at: index) }
            values.insert(contentsOf: draft?.applications ?? [], at: index ?? values.count)
            result.bundlePaths = nil
            result.processes = []
            result.processPatterns = nil
            result.bundleIdentifiers = nil
            for app in values {
                let id = draft?.bundleIdentifiers?[app.value] ?? rule.bundleIdentifiers?[app.value]
                try result.addApplication(app, identifier: id)
            }
        case .exclusion(let index):
            guard rule.hasServices else { throw SourceIssue.stale }
            if let draft, draft.addresses.isEmpty { throw SourceIssue.invalid(String(localized: "请输入目标地址。", table: "Rules")) }
            var values = rule.excludedAddresses ?? []
            if let index {
                guard values.indices.contains(index) else { throw SourceIssue.stale }
                values.remove(at: index)
            }
            values.insert(contentsOf: draft?.addresses ?? [], at: index ?? values.count)
            result.excludedAddresses = values.isEmpty ? nil : values
        case .address(let index):
            if let draft, draft.addresses.isEmpty { throw SourceIssue.invalid(String(localized: "请输入目标地址。", table: "Rules")) }
            if let index {
                guard rule.addresses.indices.contains(index) else { throw SourceIssue.stale }
                result.addresses.remove(at: index)
            }
            result.addresses.insert(contentsOf: draft?.addresses ?? [], at: index ?? result.addresses.count)
        }
        if let issue = result.issue { throw SourceIssue.invalid(issue) }
        return result
    }
}
