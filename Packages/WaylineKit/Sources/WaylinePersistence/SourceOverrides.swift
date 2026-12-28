import Foundation
import WaylineApplication
import WaylineDomain
import Yams

// Source identifiers include whole rule strings. Swift String equality
// coalesces canonical spellings that are distinct keys in Mihomo.
extension String {
    var sourceKey: Data { Data(utf8) }
}

/// Only user-authored fragments and exact exclusions are persisted.
struct SourceOverrides: Codable {
    struct Section: Codable {
        var add: [String] = []
        var remove: [String] = []
        // Anchors may disappear on refresh. Retain masking only for the
        // lifetime of the saved exclusion, including older archives.
        var masked: [String]?

        var exclusions: Set<Data> { Set(remove.map(\.sourceKey)) }
    }

    var version = 1
    var links: ConfigurationLinks?
    var enabled = true
    private var sections: [String: Section] = [:]
    // For rules, add is the leading block. The trailing block precedes the first fallback.
    private var append: [String] = []

    var isEmpty: Bool {
        append.isEmpty && sections.values.allSatisfy { $0.add.isEmpty && $0.remove.isEmpty }
    }

    private subscript(_ kind: ResourceKind) -> Section {
        get { sections[kind.rawValue] ?? Section() }
        set { sections[kind.rawValue] = newValue }
    }

    private static func scalar(_ value: String) -> Node { Node(value, .implicit, .doubleQuoted) }

    private static func fallback(_ row: SourceRow) -> Bool {
        row.type == "MATCH" || row.type == "FINAL"
    }

    func merge(_ raw: SourceDocument, parsed: Node? = nil, previewOnly: Bool = false,
               retainRules: Bool = false) throws -> SourceDocument {
        let active = enabled && !previewOnly
        var result = raw
        if let links { result.links = links }
        if isEmpty {
            result.enabled = enabled
            result.mergedText = raw.text
            result.mergedPreview = raw.preview
            for row in raw[.rules] where Self.fallback(row) {
                result.resources[.rules]?[row.id].origin = .fallback
            }
            try diagnose(&result)
            return result
        }
        var root = try parsed ?? SourceYAML.parse(raw.text)
        var presentation: Node = ["enabled": Node(enabled ? "true" : "false")]
        var origins = [ResourceKind: [(ResourceOrigin, Int)]]()
        var conflicts = [ResourceKind: [SourceRow]]()
        var removed = [ResourceKind: [SourceRow]]()
        var addedCount = append.count
        var names = Set<Data>()
        var providers = [ResourceKind: Set<Data>]()
        for kind in [ResourceKind.nodes, .groups, .ruleProviders, .proxyProviders] {
            for row in raw[kind] {
                if kind.isProvider { providers[kind, default: []].insert(row.key(kind).sourceKey) }
                else { names.insert(row.key(kind).sourceKey) }
            }
        }
        let removedGroups = self[.groups].exclusions
        let removedPools = self[.proxyProviders].exclusions
        let removedNodes = self[.nodes].exclusions
        let activePools = (providers[.proxyProviders] ?? []).subtracting(removedPools)
        var activeNodes = removedNodes.isEmpty ? raw[.nodes] : raw[.nodes].filter { !removedNodes.contains($0.key(.nodes).sourceKey) }
        let originalGroups = Dictionary(raw[.groups].map { ($0.key(.groups).sourceKey, $0) }, uniquingKeysWith: { first, _ in first })
        for kind in ResourceKind.allCases {
            let section = self[kind]
            let key = kind.rawValue
            let rules = kind == .rules
            let provider = kind.isProvider
            let excluded = section.exclusions
            let source = root[key]
            let entries = provider ? source?.mapping?.map { Node([($0.key, $0.value)]) } ?? []
                                   : source?.sequence?.map { $0 } ?? []
            var original = [Node]()
            var positions = [(ResourceOrigin, Int)]()
            let masked = Set((section.masked ?? []).map(\.sourceKey))
            var hidden = [Data: SourceRow]()
            for row in raw[kind] {
                let name = row.key(kind).sourceKey
                if excluded.contains(name) {
                    hidden[name] = row
                    if active { continue }
                }
                original.append(entries[row.id])
                positions.append((rules && Self.fallback(row) ? .fallback : .original, row.id))
            }
            for (i, name) in section.remove.enumerated() {
                let old = hidden[name.sourceKey]
                var sensitive = masked.contains(name.sourceKey) || (rules ? ParsedRule.isSensitive(name) : raw.hidesName(name))
                if rules && !raw.hiddenNames.isEmpty {
                    // The cached raw snapshot can omit reference indexing.
                    let rule = ParsedRule(name)
                    sensitive = sensitive || raw.hiddenNames.contains(rule.target) || !raw.hiddenNames.isDisjoint(with: rule.providers)
                }
                var row = SourceRow(id: i, title: sensitive ? "••••" : (old?.title ?? name),
                                    type: old?.type ?? "", detail: old?.detail ?? String(localized: "原始资源已不存在", table: "Subscriptions"),
                                    values: old?.values ?? [:], yaml: old?.yaml ?? "")
                row.origin = .removed
                removed[kind, default: []].append(row)
            }
            addedCount += section.add.count
            let additions = try section.add.map { rules ? Self.scalar($0) : try SourceYAML.parse($0) }
            if !section.add.isEmpty || !excluded.isEmpty || (rules && !append.isEmpty) {
                var view: Node = ["remove": Node(section.remove.map(Self.scalar))]
                view[rules ? "prepend" : "add"] = Node(additions)
                if rules { view["append"] = Node(append.map(Self.scalar)) }
                presentation[key] = view
            }
            if active && rules {
                let split = positions.firstIndex { $0.0 == .fallback } ?? original.count
                original.insert(contentsOf: append.map(Self.scalar), at: split)
                positions.insert(contentsOf: append.indices.map { (.append, $0) }, at: split)
                original.insert(contentsOf: additions, at: 0)
                positions.insert(contentsOf: additions.indices.map { (.prepend, $0) }, at: 0)
            } else if active {
                for (i, node) in additions.enumerated() {
                    let name = provider ? node.mapping?.first?.key.string : node["name"]?.string
                    guard let name else { throw Subscription.Failure.invalid }
                    let identity = name.sourceKey
                    let unique = provider ? providers[kind, default: []].insert(identity).inserted : names.insert(identity).inserted
                    var implicitCollision = false
                    if kind == .proxyProviders,
                       let group = originalGroups[identity], !removedGroups.contains(identity) {
                        implicitCollision = GroupYAML.createsProvider(group.values, nodes: activeNodes) == true
                    } else if kind == .groups, activePools.contains(identity) {
                        let group = try SourceYAML.row(.groups, i, node)
                        implicitCollision = GroupYAML.createsProvider(group.values, nodes: activeNodes) == true
                    }
                    if !unique || implicitCollision {
                        // A refresh may introduce a collision. Keep the user's copy editable.
                        let value = provider ? node.mapping?.first?.value : node
                        guard let value else { throw Subscription.Failure.invalid }
                        var row = try SourceYAML.row(kind, -i - 1, value,
                                                     provider: provider ? name : nil)
                        row.conflict = true
                        row.origin = .added
                        row.offset = i
                        conflicts[kind, default: []].append(row)
                        continue
                    }
                    if kind == .nodes { activeNodes.append(try SourceYAML.row(.nodes, i, node)) }
                    original.append(node)
                    positions.append((.added, i))
                }
            }
            origins[kind] = positions
            if active && (!additions.isEmpty || !hidden.isEmpty || (rules && !append.isEmpty)) {
                root[key] = provider ? Node(original.compactMap { entry -> (Node, Node)? in entry.mapping?.first }) : Node(original)
            }
        }
        let changed = active && (addedCount > 0 || !removed.isEmpty)
        var missing = [SourceUse]()
        var reportedExcludedRule = false
        let merged = changed ? try SourceYAML.encoded(root) : raw.text
        if changed {
            let checked = try SourceYAML.parse(merged)
            guard checked == root else {
                throw SourceIssue.invalid(String(localized: "合并后配置结构发生变化，请检查 YAML 锚点或别名。", table: "Subscriptions"))
            }
            let targets = removedNodes.union(removedGroups)
            let ruleSets = self[.ruleProviders].exclusions
            // An excluded original can still reserve a suspended addition's name.
            // Its custom uses have no active definition for the normal index to find.
            var suspendedUses = [(ResourceKind, Int, SourceUse)]()
            var paused = [ResourceKind: [Data: Int]]()
            for (kind, rows) in conflicts {
                for row in rows { paused[kind, default: [:]][row.key(kind).sourceKey] = row.id }
            }
            let positions = origins[.rules] ?? []
            result = try SourceYAML.document(merged, id: raw.id, version: raw.version, parsed: checked,
                                             retainRules: retainRules, hiddenNames: raw.hiddenNames,
                                             cachedPool: { index in
                // An untouched original with an unchanged index has the same immutable payload.
                guard let rows = origins[.proxyProviders], rows.indices.contains(index),
                      rows[index].0 == .original, rows[index].1 == index else { return nil }
                return raw[.proxyProviders][index]
            }, cachedRuleRow: { index in
                guard positions.indices.contains(index) else { return nil }
                let (origin, offset) = positions[index]
                return origin.custom ? nil : raw[.rules][offset]
            }, cached: { index in
                guard positions.indices.contains(index) else { return nil }
                let (origin, offset) = positions[index]
                guard !origin.custom, raw.parsedRules.indices.contains(offset) else { return nil }
                return raw.parsedRules[offset]
            }, onMissing: { use, name, provider in
                if !conflicts.isEmpty, let owner = use.owner, let i = use.index, origins[owner]?[i].0.custom == true {
                    for kind in provider.kinds {
                        if let id = paused[kind]?[name.sourceKey] {
                            suspendedUses.append((kind, id, use))
                        }
                    }
                }
                let excluded = (provider == .ruleProvider ? ruleSets : provider == .proxyProvider ? removedPools : targets).contains(name.sourceKey)
                if use.owner == .rules {
                    guard excluded, !reportedExcludedRule else { return }
                    reportedExcludedRule = true
                }
                if excluded && use.owner != .groups && missing.count < 5 { missing.append(use) }
            })
            for (kind, id, use) in suspendedUses {
                result.references[kind, default: [:]][id, default: []].append(use)
            }
        }
        for (kind, indices) in origins {
            guard result[kind].count == indices.count else { throw Subscription.Failure.invalid }
            for (i, position) in indices.enumerated() {
                result.resources[kind]?[i].origin = position.0
                result.resources[kind]?[i].offset = position.1
            }
        }
        if let links { result.links = links }
        result.mergedText = merged
        result.mergedPreview = result.preview
        result.text = raw.text
        result.preview = raw.preview
        result.enabled = enabled
        result.removed = removed
        result.addedCount = addedCount
        for kind in ResourceKind.allCases { result.originalCounts[kind] = raw[kind].count }
        result.originalExternalProviders = raw.externalProviders
        result.conflicts = conflicts
        if !conflicts.isEmpty {
            result.separateConflictingReferences()
            try SourceReferences.indexSuspended(in: &result)
            result.conflictNotice = result.notices.count
            result.notices.append(String(localized: "附加资源与来源重名，合并输出已暂停。请在附加资源中改名并确认关联引用。", table: "Subscriptions"))
        }
        if addedCount > 0 || !removed.isEmpty { result.overrideYAML = try SourceYAML.encoded(presentation) }
        for use in missing { result.notices.append(use.location + String(localized: " 引用了已移除的资源。", table: "Subscriptions")) }
        try diagnose(&result)
        return result
    }

    private func diagnose(_ result: inout SourceDocument) throws {
        try RuleProviderDiagnostics.inspect(&result)
        try ProxyProviderDiagnostics.inspect(&result)
        let targets = GroupYAML.Targets(result)
        var duplicates = targets.duplicates
        var names = Set<Data>()
        for row in result[.ruleProviders] where !names.insert(row.key(.ruleProviders).sourceKey).inserted {
            duplicates.insert(row.key(.ruleProviders))
        }
        if !duplicates.isEmpty {
            for name in duplicates { result.errors.insert(.duplicate(name)) }
            result.notices.append(String(localized: "来源中有重复名称或占用了内置出口名称，请检查原始配置。", table: "Subscriptions"))
        }
        for (kind, rows) in result.conflicts {
            for row in rows { result.errors.insert(.collision(kind, row.key(kind))) }
        }
        if ResourceKind.allCases.allSatisfy({ result[$0].isEmpty }) {
            result.notices.append(String(localized: "当前没有可用资源，请检查移除记录或原始配置。", table: "Subscriptions"))
        }
        let nodes = Dictionary(result[.nodes].map { ($0.key(.nodes).sourceKey, $0) }, uniquingKeysWith: { first, _ in first })
        for row in result[.groups] {
            let title = row.title == "••••" ? "#\(row.id + 1)" : "「\(row.title.prefix(40))」"
            let prefix = String(localized: "策略组\(title)：", table: "Subscriptions")
            if let issue = targets.issue(row) {
                result.errors.insert(.group(row.key(.groups), issue))
                result.resources[.groups]?[row.id].groupIssue = issue
                result.groupNotices[result.notices.count] = row.id
                result.notices.append(prefix + issue)
            } else {
                let fields = row.values
                if let warning = GroupYAML.filterIssue(fields) { result.notices.append(prefix + warning.message) }
                let members = GroupSettings.list(fields["proxies"])
                if row.type == "select", let name = fields["default-selected"], !name.isEmpty,
                   !members.contains(where: { $0.utf8.elementsEqual(name.utf8) }), !GroupSettings.includes("include-all-providers", fields),
                   (fields["use"] ?? "").isEmpty,
                   (nodes[name.sourceKey].map { GroupSettings.inclusion(of: $0, in: fields) } ?? false) == false {
                    result.notices.append(prefix + String(localized: "默认成员已失效，将使用首个成员。", table: "Subscriptions"))
                }
                if GroupSettings.includes("include-all-proxies", fields), !members.isEmpty {
                    if members.compactMap({ nodes[$0.sourceKey] }).contains(where: { GroupSettings.inclusion(of: $0, in: fields) == true }) {
                        result.notices.append(prefix + String(localized: "指定节点与自动引入的节点重复，请检查顺序与分配。", table: "Subscriptions"))
                    }
                }
            }
        }
        result.cycles = SourceReferences.cycles(in: result)
        if result.cycles.isEmpty && result[.groups].contains(where: { GroupSettings.includes("include-all-proxies", $0.values) }),
           !SourceReferences.cycles(in: result, possible: true).isEmpty {
            result.notices.append(String(localized: "复杂筛选可能引入拨号代理循环，请核对策略组与节点的依赖。", table: "Subscriptions"))
        }
        if let cycle = result.cycles.first {
            let path = cycle.prefix(5).map { name in
                result.hidesName(name) ? "••••" : String(name.prefix(30))
            }.joined(separator: " → ")
            result.notices.append(String(localized: "策略组或拨号代理存在循环引用（\(path)），请修复后再使用合并结果。", table: "Subscriptions"))
        }
        if !result.ruleErrors.isEmpty, let row = result[.rules].first(where: { $0.ruleIssue != nil }) {
            result.ruleNotices[result.notices.count] = row.id
        }
        result.notices.append(contentsOf: result.ruleErrors)
        let rules = result[.rules]
        let additions = Set((self[.rules].add + append).map(\.sourceKey))
        if result.enabled && !additions.isEmpty {
            var seen = Set<Data>()
            if rules.contains(where: { additions.contains($0.yaml.sourceKey) && !seen.insert($0.yaml.sourceKey).inserted }) {
                result.notices.append(String(localized: "附加规则与其他规则内容完全相同，请检查是否需要保留。", table: "Subscriptions"))
            }
        }
        if let first = rules.firstIndex(where: Self.fallback), first != rules.count - 1 {
            result.notices.append(String(localized: "兜底规则之后仍有规则，请检查匹配顺序。", table: "Subscriptions"))
        }
    }

    mutating func apply(_ change: SourceChange, to doc: SourceDocument) throws {
        switch change {
        case .links(let value):
            guard enabled else { throw SourceIssue.stale }
            links = value
            return
        case .enable(let on): enabled = on; return
        case .clear:
            let active = enabled
            self = SourceOverrides()
            enabled = active
            return
        default: break
        }
        guard enabled && !doc.mergeFailed else { throw SourceIssue.invalid(String(localized: "请先检查配置覆写。", table: "Subscriptions")) }
        func row(_ kind: ResourceKind, _ id: Int) throws -> SourceRow {
            if doc[kind].indices.contains(id) { return doc[kind][id] }
            if let conflict = doc.conflicts[kind]?.first(where: { $0.id == id }) { return conflict }
            throw SourceIssue.stale
        }
        switch change {
        case .restore(let kind, let ids):
            let previous = self[kind].remove
            guard ids.allSatisfy(previous.indices.contains) else { throw SourceIssue.stale }
            self[kind].remove = previous.enumerated().compactMap { ids.contains($0.offset) ? nil : $0.element }
            let restored = Set(ids.map { previous[$0].sourceKey })
            self[kind].masked?.removeAll { restored.contains($0.sourceKey) }
        case .delete(let kind, let ids):
            if let first = doc.usages(of: kind, indices: ids, deleting: true).first {
                throw SourceIssue.invalid(String(localized: "仍有引用，位于\(first)。", table: "Subscriptions"))
            }
            // Snapshot IDs are stable even when an unmodified source has no override offsets.
            let chosen = try ids.sorted().map { try row(kind, $0) }
            if kind == .proxyProviders, doc[kind].contains(where: { ids.contains($0.id) }),
               doc[kind].allSatisfy({ ids.contains($0.id) }),
               doc[.groups].contains(where: {
                   GroupSettings.includes("include-all-providers", $0.values) &&
                   !GroupSettings.includes("include-all-proxies", $0.values) &&
                   GroupSettings.list($0.values["proxies"]).isEmpty
               }) {
                throw SourceIssue.invalid(String(localized: "移除最后一个集合会使动态策略组失去所有成员，请先调整策略组。", table: "Subscriptions"))
            }
            var section = self[kind]
            var excluded = section.exclusions
            var leading = Set<Int>(), trailing = Set<Int>()
            for item in chosen {
                if kind == .groups && item.origin.custom { links?.groups[item.key(kind)] = nil }
                switch item.origin {
                case .append: trailing.insert(item.offset)
                case .added, .prepend: leading.insert(item.offset)
                default:
                    let name = item.key(kind)
                    guard excluded.insert(name.sourceKey).inserted else { continue }
                    section.remove.append(name)
                    if item.title == "••••" {
                        if section.masked == nil { section.masked = [] }
                        section.masked?.append(name)
                    }
                }
            }
            if !leading.isEmpty {
                section.add = section.add.enumerated().compactMap { leading.contains($0.offset) ? nil : $0.element }
            }
            if !trailing.isEmpty {
                append = append.enumerated().compactMap { trailing.contains($0.offset) ? nil : $0.element }
            }
            self[kind] = section
        case .moveRule(let from, let to):
            let a = try row(.rules, from), b = try row(.rules, to)
            guard a.origin.custom, a.origin == b.origin else { throw SourceIssue.stale }
            if a.origin == .append { append.insert(append.remove(at: a.offset), at: b.offset) }
            else {
                let value = self[.rules].add.remove(at: a.offset)
                self[.rules].add.insert(value, at: b.offset)
            }
        case .rule(let index, let value, let trailing):
            if let issue = RuleChoices(doc).issue(ParsedRule(value)) { throw SourceIssue.invalid(issue) }
            if let index {
                let old = try row(.rules, index)
                guard old.origin.custom else { throw SourceIssue.stale }
                if old.origin == .append {
                    if trailing { append[old.offset] = value; return }
                    append.remove(at: old.offset)
                } else {
                    if !trailing { self[.rules].add[old.offset] = value; return }
                    self[.rules].add.remove(at: old.offset)
                }
            }
            if trailing { append.append(value) } else { self[.rules].add.append(value) }
        case .fields(let kind, let index, _), .fragment(let kind, let index, _):
            let old = try index.map { try row(kind, $0) }
            guard old?.origin.custom != false else { throw SourceIssue.invalid(String(localized: "原始资源只读，请复制后编辑。", table: "Subscriptions")) }
            var draft: SourceRow
            if case .fields(_, _, let fields) = change {
                draft = try SourceYAML.draft(kind, yaml: old?.yaml ?? "", fields: fields)
            } else if case .fragment(_, _, let text) = change {
                draft = try SourceYAML.draft(kind, yaml: text, fields: [:])
            } else { throw SourceIssue.stale }
            if kind == .rules {
                try apply(.rule(index, draft.yaml, append: old?.origin == .append), to: doc)
                return
            }
            if kind == .groups, let old, let choice = old.values["default-selected"],
               draft.values["default-selected"] == choice, !GroupSettings.dynamic(draft.values),
               GroupSettings.list(old.values["proxies"]).contains(choice),
               !GroupSettings.list(draft.values["proxies"]).contains(choice) {
                draft = try SourceYAML.draft(.groups, yaml: draft.yaml, fields: ["default-selected":""])
            }
            let name = draft.key(kind)
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  draft.values["type"]?.isEmpty == false,
                  kind.isProvider || !SourceReferences.reserved.contains(name)
            else { throw SourceIssue.invalid(String(localized: "请检查名称和类型，不能使用内置出口名称。", table: "Subscriptions")) }
            if kind == .groups || kind == .nodes {
                guard GroupSettings.validName(name), old?.key(kind) == name || name == name.trimmingCharacters(in: .whitespaces) else {
                    throw SourceIssue.invalid(String(localized: "名称不能包含换行、控制字符或首尾空格。", table: "Subscriptions"))
                }
                let ambiguous = doc.groupExclusions(index: nil)
                if !ambiguous.isEmpty {
                    for key in ["proxies", "default-selected", "empty-fallback", "dialer-proxy"] {
                        let added = Set(GroupSettings.list(draft.values[key])).subtracting(GroupSettings.list(old?.values[key]))
                        guard ambiguous.isDisjoint(with: added) else { throw SourceIssue.invalid(String(localized: "不能新增对重名资源的引用，请先解决名称冲突。", table: "Subscriptions")) }
                    }
                }
            }
            if kind == .groups, let issue = GroupYAML.Targets(doc).issue(draft, editing: true) {
                throw SourceIssue.invalid(issue)
            }
            if kind == .proxyProviders { try ProxyProviderDiagnostics.validate(draft, replacing: old, in: doc) }
            if kind == .groups {
                let ambiguous = Set((doc.conflicts[.proxyProviders] ?? []).map { $0.key(.proxyProviders).sourceKey })
                func activeUses(_ fields: [String:String]) -> Set<Data> {
                    GroupSettings.includes("include-all-providers", fields) ? [] : Set(GroupSettings.list(fields["use"]).map(\.sourceKey))
                }
                let added = activeUses(draft.values).subtracting(activeUses(old?.values ?? [:]))
                if !ambiguous.isDisjoint(with: added) { throw SourceIssue.invalid(String(localized: "代理集合名称冲突，请先解决冲突。", table: "Subscriptions")) }
            }
            if kind == .ruleProviders {
                try RuleProviderDiagnostics.validate(draft, replacing: old, in: doc)
            }
            if kind == .nodes { try NodeYAML.validate(draft, document: doc, replacing: old) }
            try SourceReferences.checkDependencies(kind, draft: draft, old: old, doc: doc)
            // Updating a paused addition in place must keep it suspended and
            // editable. Only a rename needs to acquire a new name.
            if let old, old.conflict, old.key(kind).utf8.elementsEqual(name.utf8) {
                self[kind].add[old.offset] = draft.yaml
                return
            }
            let namespace: [ResourceKind] = kind.namespace
            for other in namespace {
                if doc.removed[other]?.contains(where: { !$0.yaml.isEmpty && $0.key(other).utf8.elementsEqual(name.utf8) }) == true {
                    throw SourceIssue.invalid(String(localized: "原始资源已占用此名称，即使已移除也不能复用。", table: "Subscriptions"))
                }
                let candidates = doc[other] + (doc.conflicts[other] ?? [])
                if candidates.contains(where: { ($0.id != index || other != kind) && $0.key(other).utf8.elementsEqual(name.utf8) }) {
                    throw SourceIssue.invalid(String(localized: "名称已被占用，请使用其他名称。", table: "Subscriptions"))
                }
            }
            if let old {
                if !name.utf8.elementsEqual(old.key(kind).utf8) {
                    try rename(kind, old: old, draft: draft, doc: doc)
                    if kind == .groups, let settings = links?.groups[old.key(kind)] {
                        links?.groups[old.key(kind)] = nil
                        links?.groups[name] = settings
                    }
                }
                self[kind].add[old.offset] = draft.yaml
            } else { self[kind].add.append(draft.yaml) }
        default: throw SourceIssue.stale
        }
    }

    // A rename preserves the order of the stored fragments, even when the merged
    // list omits a suspended owner. Compare those fragments, not display names.
    func changedReferences(in next: Self, excluding renamed: LegacyResource,
                           document: SourceDocument) -> [LegacyResource] {
        var result = [LegacyResource]()
        for kind in ResourceKind.allCases {
            for row in document[kind] + (document.conflicts[kind] ?? []) where row.origin.custom {
                if kind == renamed.kind && row.id == renamed.row.id { continue }
                let before = row.origin == .append ? append : self[kind].add
                let after = row.origin == .append ? next.append : next[kind].add
                if !before[row.offset].utf8.elementsEqual(after[row.offset].utf8) {
                    result.append(LegacyResource(kind, row))
                }
            }
        }
        return result
    }

    // Reuse exact-token reconciliation. Only edits to user-owned rows may be persisted.
    private mutating func rename(_ kind: ResourceKind, old: SourceRow, draft: SourceRow, doc: SourceDocument) throws {
        guard !doc.hasOriginalReference(to: kind, index: old.id) else {
            throw SourceIssue.invalid(String(localized: "原始配置仍在引用此名称，无法同步修改。", table: "Subscriptions"))
        }
        // Resolve against additions alone. Upstream names and references must never
        // participate, including when two different resource kinds share a name.
        let empty = try SourceYAML.document("{}", id: doc.id, version: doc.version)
        let local = try merge(empty)
        guard let item = local[kind].first(where: { $0.offset == old.offset }) else { throw SourceIssue.stale }
        let text = try SourceYAML.applying(.fragment(kind, item.id, draft.yaml), to: local.workingText)
        let updated = try SourceYAML.document(text, id: doc.id, version: doc.version)
        for section in ResourceKind.allCases {
            for item in local[section] {
                let yaml = updated[section][item.id].yaml
                guard !yaml.utf8.elementsEqual(item.yaml.utf8) else { continue }
                if item.origin == .append { append[item.offset] = yaml }
                else { self[section].add[item.offset] = yaml }
            }
        }
    }
}

// Transient adapter for the shared form validation and exact reference edits.
// Personal definitions have no upstream, exclusions or saved override layer.
extension SourceOverrides {
    init(editableNodes: [String], groups: [String]) {
        self.init()
        self[.nodes].add = editableNodes
        self[.groups].add = groups
    }
}
