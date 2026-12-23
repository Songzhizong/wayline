import Foundation

public enum GroupSettings {
    public static let types = ["select", "url-test", "fallback", "load-balance"]
    public static let labels = ["select":String(localized: "手动选择"), "url-test":String(localized: "自动选择"), "fallback":String(localized: "故障转移"), "load-balance":String(localized: "负载均衡")]
    public static let strategies = ["consistent-hashing", "round-robin", "sticky-sessions"]
    public static let algorithms = ["":String(localized: "内核默认"), "consistent-hashing":String(localized: "一致性哈希", table: "Subscriptions"), "round-robin":String(localized: "轮询", table: "Subscriptions"), "sticky-sessions":String(localized: "会话保持", table: "Subscriptions")]
    public static let builtins = ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE"]

    public static func list(_ field: String?) -> [String] {
        (field ?? "").split(separator: "\n").map(String.init)
    }

    public static func includes(_ key: String, _ fields: [String:String]) -> Bool {
        fields[key] == "true" || fields["include-all"] == "true"
    }

    public static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !name.contains(where: \.isNewline) && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static let protocols = ["ss":"Shadowsocks", "shadowsocks":"Shadowsocks", "ssr":"ShadowsocksR",
        "vmess":"VMess", "vless":"VLESS", "trojan":"Trojan", "hysteria2":"Hysteria2", "hy2":"Hysteria2",
        "tuic":"TUIC", "anytls":"AnyTLS", "http":"Http", "socks5":"Socks5"]

    public static func exclusions(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: "|").compactMap {
            let name = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            let canonical = protocols[name.lowercased()] ?? name
            return !name.isEmpty && seen.insert(canonical.lowercased()).inserted ? canonical : nil
        }
    }

    public static func dynamic(_ fields: [String:String]) -> Bool {
        includes("include-all-proxies", fields) || includes("include-all-providers", fields) || !(fields["use"] ?? "").isEmpty
    }

    public static func incompatible(_ fields: [String:String]) -> String? {
        guard let type = fields["type"], types.contains(type) else { return nil }
        for (key, owner) in [("strategy","load-balance"), ("hash-key","load-balance"),
                             ("default-selected","select"), ("tolerance","url-test")] {
            if type != owner && fields[key] != nil { return String(localized: "当前策略类型不使用 \(key)，请在 YAML 中移除该字段。", table: "Subscriptions") }
        }
        if fields["strategy"] == "round-robin" && fields["hash-key"] != nil { return String(localized: "轮询不支持 hash-key，请在 YAML 中移除该字段。", table: "Subscriptions") }
        return nil
    }

    // Runtime names are opaque. Match the original names before resolving
    // source IDs. Bound both backtracking and expansion of untrusted patterns.
    package static func matches(_ pattern: String, _ name: String) -> Bool? {
        if pattern.isEmpty { return true }
        for part in pattern.components(separatedBy: "\u{60}") {
            guard let expression = NameExpression(part), let match = expression.matches(name) else { return nil }
            if match { return true }
        }
        return false
    }

    package static func ordered<Element>(_ items: [Element], by pattern: String, name: (Element) -> String) -> [Element]? {
        guard pattern.contains("\u{60}") else { return items }
        let parts = pattern.components(separatedBy: "\u{60}")
        var remaining = items
        var result: [Element] = []
        for part in parts {
            guard let expression = NameExpression(part) else { return nil }
            var next: [Element] = []
            for item in remaining {
                guard let hit = expression.matches(name(item)) else { return nil }
                if hit { result.append(item) } else { next.append(item) }
            }
            remaining = next
        }
        return result + remaining
    }

    public static func inclusion(of node: SourceRow, in fields: [String:String]) -> Bool? {
        guard includes("include-all-proxies", fields) else { return false }
        let name = node.key(.nodes)
        let include = matches(fields["filter"] ?? "", name)
        let exclude = fields["exclude-filter"].flatMap { $0.isEmpty ? false : matches($0, name) }
        if include == false || exclude == true { return false }
        let type = protocols[node.type.lowercased()] ?? node.type
        if (fields["exclude-type"] ?? "").split(separator: "|").contains(where: { $0.lowercased() == type.lowercased() }) { return false }
        if include == nil || (fields["exclude-filter"] != nil && exclude == nil) { return nil }
        return true
    }

    package static func summary(_ fields: [String:String]) -> String {
        var parts = [String]()
        if fields["type"] == "load-balance", let key = fields["strategy"], let label = algorithms[key] { parts.append(label) }
        let count = list(fields["proxies"]).count
        if count > 0 { parts.append(String(localized: "\(count) 个指定成员", table: "Subscriptions")) }
        if includes("include-all-proxies", fields) { parts.append(String(localized: "全部节点")) }
        if includes("include-all-providers", fields) { parts.append(String(localized: "全部代理集合", table: "Subscriptions")) }
        else if let use = fields["use"], !use.isEmpty { parts.append(String(localized: "\(list(use).count) 个代理集合", table: "Subscriptions")) }
        if ["filter","exclude-filter","exclude-type"].contains(where: { !(fields[$0] ?? "").isEmpty }) { parts.append(String(localized: "已筛选")) }
        if fields["hidden"] == "true" { parts.append(String(localized: "已隐藏", table: "Subscriptions")) }
        return parts.joined(separator: " · ")
    }
}

// Values in inactive controls live only for the lifetime of this editor.
public struct GroupDraft {
    public struct Member: Identifiable {
        public let id = UUID()
        public let name: String
        public init(_ name: String) { self.name = name }
    }
    public private(set) var members = [Member]()
    public private(set) var selected = Set<String>()
    public private(set) var membersChanged = false
    public private(set) var clearedDefault = false

    public mutating func replace(_ rows: [Member], fields: inout [String:String]) {
        let previous = selected
        members = rows
        selected = Set(rows.map(\.name))
        membersChanged = true
        if let name = fields["default-selected"], previous.contains(name), !selected.contains(name),
           !GroupSettings.dynamic(fields) {
            fields["default-selected"] = ""
            clearedDefault = true
        }
    }

    public func serialized(_ fields: [String:String]) -> [String:String] {
        guard membersChanged else { return fields }
        var result = fields
        result["proxies"] = members.map(\.name).joined(separator: "\n")
        return result
    }

    private var saved = [String:String]()
    public init() {}

    public mutating func acceptYAML(_ fields: [String:String]) {
        members = GroupSettings.list(fields["proxies"]).map(Member.init)
        selected = Set(members.map(\.name))
        membersChanged = false
        clearedDefault = false
        // An explicit YAML value or deletion wins over an older inactive draft.
        for key in Array(saved.keys) where fields[key] != nil { saved[key] = nil }
        if !GroupSettings.includes("include-all-providers", fields) { saved["use"] = nil }
        switch fields["type"] {
        case "select": saved["default-selected"] = nil
        case "url-test": saved["tolerance"] = nil
        case "load-balance":
            saved["strategy"] = nil
            if fields["strategy"] != "round-robin" { saved["hash-key"] = nil }
        default: break
        }
    }

    public mutating func change(_ key: String, to value: String, fields: inout [String:String]) {
        func activate(_ key: String, _ active: Bool) {
            if active {
                if let old = saved.removeValue(forKey: key) { fields[key] = old }
            } else if let old = fields[key], !old.isEmpty {
                saved[key] = old
                fields[key] = ""
            }
        }
        switch key {
        case "include-all-proxies", "include-all-providers":
            let nodes = key == "include-all-proxies" ? value == "true" : GroupSettings.includes("include-all-proxies", fields)
            let providers = key == "include-all-providers" ? value == "true" : GroupSettings.includes("include-all-providers", fields)
            fields["include-all"] = nodes && providers ? "true" : ""
            fields["include-all-proxies"] = nodes && !providers ? "true" : ""
            fields["include-all-providers"] = providers && !nodes ? "true" : ""
            activate("use", !providers)
            return
        case "default-selected": clearedDefault = false
        case "type":
            activate("default-selected", value == "select")
            activate("tolerance", value == "url-test")
            activate("strategy", value == "load-balance")
            activate("hash-key", value == "load-balance" && fields["strategy"] != "round-robin")
        case "strategy": activate("hash-key", value != "round-robin")
        default: break
        }
        fields[key] = value
    }
}

extension SourceDocument {
    package func dependencyGraph(replacing kind: ResourceKind? = nil, old: SourceRow? = nil,
                                 draft: SourceRow? = nil, possible: Bool = false) -> [String:[String]] {
        func rows(_ section: ResourceKind) -> [SourceRow] {
            guard section == kind, let draft else { return self[section] }
            return self[section].filter { $0.id != old?.id } + [draft]
        }
        var edges = [String:[String]]()
        let dialers = rows(.nodes).filter { !($0.values["dialer-proxy"] ?? "").isEmpty }
        for node in dialers { edges[node.key(.nodes)] = node.dependencies(.nodes) }
        for group in rows(.groups) {
            var targets = group.dependencies(.groups)
            if GroupSettings.includes("include-all-proxies", group.values) {
                for node in dialers where GroupSettings.inclusion(of: node, in: group.values) ?? possible {
                    targets.append(node.key(.nodes))
                }
            }
            edges[group.key(.groups), default: []] += targets
        }
        return edges
    }

    // Exclude all reverse dependencies, including nodes dialling through this group.
    public func groupExclusions(index: Int?) -> Set<String> {
        var blocked = Set([ResourceKind.nodes, .groups].flatMap { kind in
            (conflicts[kind] ?? []).map { $0.key(kind) }
        })
        guard let index, self[.groups].indices.contains(index) else { return blocked }
        var reverse = [String:[String]]()
        for (name, targets) in dependencyGraph() {
            for target in targets { reverse[target, default: []].append(name) }
        }
        var stack = [self[.groups][index].key(.groups)]
        while let name = stack.popLast() {
            if blocked.insert(name).inserted { stack += reverse[name] ?? [] }
        }
        return blocked
    }
}

extension SourceRow {
    package func dependencies(_ kind: ResourceKind) -> [String] {
        if kind == .nodes { return GroupSettings.list(values["dialer-proxy"]) }
        return GroupSettings.list(values["proxies"]) + GroupSettings.list(values["empty-fallback"])
    }
}

package struct NameExpression {
    private let regex: NSRegularExpression

    package init?(_ pattern: String) {
        guard pattern.utf8.count <= 4096,
              let compiled = try? NSRegularExpression(pattern: pattern.isEmpty ? "(?:)" : pattern) else { return nil }
        regex = compiled
    }

    private func enumerate(_ name: String, visit: @escaping (NSTextCheckingResult) -> Bool) -> Bool {
        guard name.utf8.count <= 4096 else { return false }
        let deadline = ContinuousClock.now + .milliseconds(20)
        var valid = true
        regex.enumerateMatches(in: name, options: .reportProgress, range: NSRange(name.startIndex..., in: name)) { match, flags, stop in
            if flags.contains(.internalError) || ContinuousClock.now >= deadline || Task.isCancelled {
                valid = false
                stop.pointee = true
            } else if let match, !visit(match) {
                stop.pointee = true
            }
        }
        return valid
    }

    package func matches(_ name: String) -> Bool? {
        var matched = false
        let valid = enumerate(name) { _ in matched = true; return false }
        return valid ? matched : nil
    }

    package func replacing(_ name: String, with template: String) -> String? {
        guard template.utf8.count <= 4096 else { return nil }
        var output = "", offset = 0
        let text = name as NSString
        let valid = enumerate(name) { match in
            output += text.substring(with: NSRange(location: offset, length: match.range.location - offset))
            output += regex.replacementString(for: match, in: name, offset: 0, template: template)
            offset = NSMaxRange(match.range)
            return output.utf8.count <= 4096
        }
        guard valid, output.utf8.count <= 4096 else { return nil }
        output += text.substring(from: offset)
        return output.utf8.count <= 4096 ? output : nil
    }
}
