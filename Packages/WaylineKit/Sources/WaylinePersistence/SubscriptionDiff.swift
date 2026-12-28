import Foundation
import WaylineApplication
import WaylineDomain
import Yams

enum SubscriptionDiff {
    typealias Change = SubscriptionChange
    typealias Field = Change.Field

    static func compare(_ old: SourceDocument, _ new: SourceDocument, oldRoot: Node, newRoot: Node) throws -> Change {
        func other(_ root: Node) -> [String: Node] {
            Dictionary((root.mapping ?? [:]).compactMap { key, value in
                guard let name = key.string, ResourceKind(rawValue: name) == nil else { return nil }
                return (name, value)
            }, uniquingKeysWith: { _, last in last })
        }
        let sections = try [ResourceKind.nodes, .groups, .proxyProviders, .rules, .ruleProviders].map { kind in
            try compare(kind, old, new)
        }
        let before = other(oldRoot), after = other(newRoot)
        let keys = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        var change = Change(sections: sections, otherChanged: !keys.isEmpty)
        if !keys.isEmpty {
            // Unknown YAML keys can themselves contain user data.
            let known: Set<String> = ["dns", "hosts", "tun", "sniffer", "profile", "mode", "ipv6",
                                      "port", "mixed-port", "socks-port", "allow-lan", "log-level",
                                      "external-controller", "listeners", "geodata-mode", "ntp", "routing-mark"]
            change.changedSettings = Set(keys.map { known.contains($0) ? $0 : "…" }).sorted()
        }
        return change
    }

    // Pair equal occurrences first. Only a unique, unchanged predicate can establish a target edit.
    private static func pairs(_ kind: ResourceKind, _ old: [SourceRow], _ new: [SourceRow]) -> [Int:Int] {
        var indices = [Data:[Int]]()
        for row in old.reversed() { indices[Data(row.key(kind).utf8), default: []].append(row.id) }
        var result = [Int:Int]()
        for row in new {
            let key = Data(row.key(kind).utf8)
            if let i = indices[key]?.popLast() { result[row.id] = i }
        }
        guard kind == .rules, result.count < min(old.count, new.count) else { return result }
        func unique(_ rows: [SourceRow]) -> [Data:Int] {
            var keys = [Data:Int]()
            for row in rows {
                let rule = ParsedRule(row.yaml, scope: .source)
                guard rule.issue == nil, let target = rule.targetRange else { continue }
                let key = Data(row.yaml.replacingCharacters(in: target, with: "\0").utf8)
                keys[key] = keys[key] == nil ? row.id : -1
            }
            return keys
        }
        let before = unique(old)
        for (key, j) in unique(new) where j >= 0 && result[j] == nil {
            if let i = before[key], i >= 0 { result[j] = i }
        }
        return result
    }

    // A longest increasing subsequence ignores ordinal shifts caused solely by insertions/removals.
    private static func stationary(_ order: [Int]) -> Set<Int> {
        var tails = [Int](), previous = [Int:Int]()
        for index in order {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if tails[middle] < index { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var keep = Set<Int>(), last = tails.last
        while let value = last { keep.insert(value); last = previous[value] }
        return keep
    }

    private static func compare(_ kind: ResourceKind, _ old: SourceDocument, _ new: SourceDocument) throws -> Change.Section {
        let a = old[kind], b = new[kind]
        let match = pairs(kind, a, b)
        let used = Set(match.values)
        let stable = stationary(b.indices.compactMap { match[$0] })
        let beforeMembers = kind == .groups ? MemberIndex(old) : nil
        let afterMembers = kind == .groups ? MemberIndex(new) : nil
        var detailBudget = 512 * 1024
        var section = Change.Section(kind, before: a.count, after: b.count)
        func record(_ x: SourceRow?, _ y: SourceRow?) throws {
            guard let row = y ?? x else { return }
            var actions = [Change.Action]()
            if let x, let y {
                if !x.yaml.utf8.elementsEqual(y.yaml.utf8) {
                    if try kind == .rules || different(x, y) { actions.append(.modified) }
                }
                if !stable.contains(x.id) { actions.append(.moved) }
            } else { actions = [x == nil ? .added : .removed] }
            guard !actions.isEmpty else { return }
            section.total += 1
            for action in actions { section.counts[action, default: 0] += 1 }
            // Protect metadata reads on very large lists. Totals always describe the full comparison.
            guard section.items.count < 2000, detailBudget > 0 else { return }
            let id = kind == .rules ? "rule:\(x?.id ?? -1):\(y?.id ?? -1)"
                : ConfigurationCatalog.identity(y == nil ? old : new, row, kind)
            let fields: [Field]
            var lists = [Change.Membership]()
            var context: [Field]?
            let name: String
            let type: String
            if kind == .rules {
                context = [-1, 1].map { delta in
                    Field(delta < 0 ? "previous" : "next",
                          x.flatMap { neighbor($0.id + delta, in: old) },
                          y.flatMap { neighbor($0.id + delta, in: new) }, changed: false)
                }
                let left = x.map { ParsedRule($0.yaml, scope: .source) }
                let right = y.map { ParsedRule($0.yaml, scope: .source) }
                type = row.type
                func target(_ rule: ParsedRule?, _ doc: SourceDocument) -> String? {
                    guard let rule else { return nil }
                    return safe(rule.target, doc)
                }
                let masked = row.title == "••••" || ParsedRule.isSensitive(row.yaml) || row.type == "未知"
                let short = (right ?? left)?.payload ?? ""
                let payload = masked ? "••••" : safe(short, y == nil ? old : new)
                name = type + (payload.isEmpty ? "" : " · " + payload)
                fields = [Field("type", x?.type, y?.type),
                          Field("match", x == nil ? nil : payload, y == nil ? nil : payload),
                          Field("target", target(left, old), target(right, new),
                                changed: left?.target != right?.target)]
            } else {
                let doc = y == nil ? old : new
                name = safe(row.title, doc)
                type = safeType(row, kind)
                fields = try describe(kind, x, y)
                if let beforeMembers, let afterMembers {
                    for key in ["proxies", "use"] where fields.contains(where: { $0.name == key && $0.changed }) {
                        let list = membership(key, x, y, beforeMembers, afterMembers)
                        lists.append(list)
                        for edit in list.edits {
                            detailBudget -= 80 + edit.name.utf8.count + (edit.token?.utf8.count ?? 0) + (edit.type?.utf8.count ?? 0)
                        }
                    }
                }
            }
            detailBudget -= id.utf8.count + name.utf8.count + type.utf8.count + 72
            for field in fields + (context ?? []) {
                detailBudget -= 36 + field.name.utf8.count + (field.before?.utf8.count ?? 0) + (field.after?.utf8.count ?? 0)
            }
            section.items.append(.init(id: id, name: name, type: type, actions: actions,
                before: x.map { $0.id + 1 }, after: y.map { $0.id + 1 }, fields: fields,
                memberships: kind == .groups ? lists : nil, context: context))
        }
        for row in a where !used.contains(row.id) { try record(row, nil) }
        for row in b {
            if row.id.isMultiple(of: 256) { try Task.checkCancellation() }
            try record(match[row.id].map { a[$0] }, row)
        }
        return section
    }

    private static func different(_ a: SourceRow, _ b: SourceRow) throws -> Bool {
        let lhs = try SourceYAML.parse(a.yaml), rhs = try SourceYAML.parse(b.yaml)
        return mapping(lhs) != mapping(rhs)
    }

    private static func mapping(_ node: Node) -> [String:Node] {
        Dictionary((node.mapping ?? [:]).compactMap { key, value in key.string.map { ($0, value) } },
                   uniquingKeysWith: { _, last in last })
    }

    private static func safe(_ text: String, _ doc: SourceDocument) -> String {
        guard text.utf8.count <= 192, !SourcePrivacy.sensitive(text), !doc.hidesName(text) else { return "••••" }
        return text
    }

    private static func safeType(_ row: SourceRow, _ kind: ResourceKind) -> String {
        if kind.isProvider { return ["http", "file", "inline"].contains(row.type) ? row.type : "—" }
        return row.displayType(kind)
    }

    private static func neighbor(_ index: Int, in document: SourceDocument) -> String? {
        guard document[.rules].indices.contains(index) else { return nil }
        let row = document[.rules][index]
        let rule = ParsedRule(row.yaml, scope: .source)
        guard rule.issue == nil, row.type != "未知", row.title != "••••",
              !ParsedRule.isSensitive(row.yaml) else { return "••••" }
        return [row.type, safe(rule.payload, document), safe(rule.target, document)]
            .filter { !$0.isEmpty }.joined(separator: ",")
    }

    private struct MemberIndex {
        let doc: SourceDocument
        var targets = [Data: (ResourceKind, Int)]()
        var pools = [Data: Int]()
        init(_ doc: SourceDocument) {
            self.doc = doc
            for kind in [ResourceKind.nodes, .groups] {
                for row in doc[kind] { targets[row.key(kind).sourceKey] = (kind, row.id) }
            }
            for row in doc[.proxyProviders] { pools[row.key(.proxyProviders).sourceKey] = row.id }
        }

        func edit(_ name: String, pool: Bool, before: Int?, after: Int?) -> Change.Member {
            let target = pool ? pools[name.sourceKey].map { (ResourceKind.proxyProviders, $0) } : targets[name.sourceKey]
            var token: String?, type: String?
            let title = safe(name, doc)
            if let (kind, index) = target, title != "••••" {
                let row = doc[kind][index]
                token = (kind == .groups ? "group:" : "") + ConfigurationCatalog.identity(doc, row, kind)
                type = safeType(row, kind)
            }
            return .init(name: title, type: type, token: token, before: before, after: after)
        }
    }

    // Match repeated names in declaration order. Inserting one member does not move all its successors.
    private static func membership(_ key: String, _ x: SourceRow?, _ y: SourceRow?,
                                   _ old: MemberIndex, _ new: MemberIndex) -> Change.Membership {
        let left = GroupSettings.list(x?.values[key]), right = GroupSettings.list(y?.values[key])
        var available = [Data: [Int]]()
        for i in left.indices.reversed() { available[left[i].sourceKey, default: []].append(i) }
        let pairs = right.map { available[$0.sourceKey]?.popLast() }
        let used = Set(pairs.compactMap { $0 })
        let fixed = stationary(pairs.compactMap { $0 })
        var edits = [Change.Member](), total = 0
        for i in left.indices where !used.contains(i) {
            total += 1
            if edits.count < 60 { edits.append(old.edit(left[i], pool: key == "use", before: i + 1, after: nil)) }
        }
        for j in right.indices {
            if let i = pairs[j], fixed.contains(i) { continue }
            total += 1
            if edits.count < 60 {
                edits.append(new.edit(right[j], pool: key == "use", before: pairs[j].map { $0 + 1 }, after: j + 1))
            }
        }
        return .init(key, edits: edits, total: total)
    }

    // Unknown keys, nested options, headers and authentication values never enter the history model.
    private static func describe(_ kind: ResourceKind, _ x: SourceRow?, _ y: SourceRow?) throws -> [Field] {
        func fields(_ row: SourceRow) throws -> [String:Node] {
            let node = try SourceYAML.parse(row.yaml)
            return mapping(kind.isProvider ? node.mapping?.first?.value ?? node : node)
        }
        let a = try x.map(fields) ?? [:]
        let b = try y.map(fields) ?? [:]
        let numeric = ["interval", "tolerance", "timeout", "port", "size-limit", "max-failed-times"]
        let flags = ["tls", "udp", "skip-cert-verify", "lazy", "include-all", "include-all-proxies", "include-all-providers"]
        let hidden = ["server", "url", "path", "password", "uuid", "cipher", "header", "filter", "exclude-filter",
                      "private-key", "username", "health-check", "override", "token", "sni", "network"]
        let known = ["type", "name", "proxies", "use", "payload", "behavior", "format"] + numeric + flags + hidden
        var result = [Field("type", x.map { safeType($0, kind) }, y.map { safeType($0, kind) })]
        for key in known.dropFirst(2) where a[key] != nil || b[key] != nil {
            func value(_ field: Node?) -> String? {
                guard let field else { return nil }
                if let seq = field.sequence, ["proxies","use","payload"].contains(key) { return String(seq.count) }
                if numeric.contains(key), let v = field.int { return String(v) }
                if flags.contains(key), let v = field.bool { return String(v) }
                if ["behavior","format"].contains(key), let v = field.string,
                   ["classical","domain","ipcidr","yaml","text","mrs"].contains(v) { return v }
                return "••••"
            }
            let changed = a[key] != b[key]
            result.append(Field(key, value(a[key]), value(b[key]), changed: changed))
            if key == "payload", changed {
                let left = a[key]?.sequence.map { Array($0) } ?? []
                let right = b[key]?.sequence.map { Array($0) } ?? []
                var remaining = [Node: Int]()
                for entry in left { remaining[entry, default: 0] += 1 }
                var shared = 0
                for entry in right where remaining[entry, default: 0] > 0 {
                    remaining[entry, default: 0] -= 1
                    shared += 1
                }
                let removed = left.count - shared
                let added = right.count - shared
                result.append(Field("payload ±", "−\(removed)", "+\(added)", changed: true))
            }
        }
        let extra = Set(a.keys).union(b.keys).subtracting(known)
        if extra.contains(where: { a[$0] != b[$0] }) {
            result.append(Field("…", x == nil ? nil : "••••", y == nil ? nil : "••••", changed: true))
        }
        return result
    }
}
