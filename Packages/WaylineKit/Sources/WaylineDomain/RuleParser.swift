import Foundation

/// Ranges always address the original decoded scalar, including inside nested predicates.
/// Ordinary rules take the third field as target. Regex and logic take the last.
public struct ParsedRule: Sendable {
    public let raw: String
    public private(set) var type = ""
    public private(set) var payload = ""
    public private(set) var target = ""
    public private(set) var parameters = [String]()
    public private(set) var issue: String?
    public private(set) var targetRange: Range<String.Index>?
    public private(set) var providerRanges = [Range<String.Index>]()
    // Include nested predicates without searching the text of regexes or domain names.
    package private(set) var requiresGeodata = false
    package private(set) var requiresOtherDatabase = false
    package private(set) var requiresProcess = false
    package private(set) var requiresRematch = false
    public var providers: [String] { providerRanges.map { String(raw[$0]) } }
    public var base: String { RuleSettings.base(type) }
    public var source: Bool { type != base && type.hasPrefix("SRC-") || parameters.contains("src") }
    public var formSupported: Bool { RuleSettings.labels[base] != nil && !RuleSettings.logic.contains(type) }
    public static func isSensitive(_ raw: String) -> Bool {
        SourcePrivacy.sensitive(raw) || raw.localizedCaseInsensitiveContains("IN-USER")
    }

    public enum Context: Sendable { case routing, classical }
    package enum Scope: Sendable { case routing, source, classical, compiledClassical }
    private let scope: Scope

    public init(_ raw: String, context: Context = .routing) {
        self.init(raw, scope: context == .routing ? .routing : .classical)
    }

    /// Only the first terminal rule of a source may use this alias. The
    /// composer emits MATCH and never sends the source spelling upstream.
    package init(_ raw: String, scope: Scope) {
        self.scope = scope
        self.raw = raw
        issue = parse(raw[...], depth: 0)
        if raw.contains(where: \.isNewline) || raw.contains("\0") { issue = String(localized: "每次只能填写一条单行规则。", table: "Rules") }
    }

    private mutating func parse(_ input: Substring, depth: Int) -> String? {
        guard depth <= 48 else { return String(localized: "逻辑条件嵌套过深，无法安全分析。", table: "Rules") }
        let classical = scope == .classical || scope == .compiledClassical
        let outer = depth == 0 && !classical
        let first = input.firstIndex(of: ",") ?? input.endIndex
        let kind = input[..<first].trimmedField.uppercased()
        let base = RuleSettings.base(kind)
        switch base {
        case "GEOSITE", "IP-ASN": requiresGeodata = true; requiresOtherDatabase = true
        case "REMATCH-NAME": requiresRematch = true
        default: if kind.hasPrefix("PROCESS-") { requiresProcess = true }
        }
        if outer { type = kind }
        guard first != input.endIndex else { return String(localized: "规则字段不完整。", table: "Rules") }
        let rest = input[input.index(after: first)...]
        let logic = RuleSettings.logic.contains(kind)
        let regex = kind.hasSuffix("-REGEX")
        let match = kind == "MATCH" || kind == "FINAL"
        guard RuleSettings.labels[base] != nil || match || kind == "UID" else {
            return String(localized: "当前 Mihomo 不支持此规则类型。")
        }
        if classical, match || kind == "RULE-SET" || kind == "SUB-RULE" {
            return String(localized: "经典规则集不支持兜底、规则集引用或子规则调用。", table: "Rules")
        }
        if !outer && (match || kind == "SUB-RULE") { return String(localized: "逻辑条件中不能使用兜底或子规则调用。", table: "Rules") }
        let body: Substring
        var destination: Substring?
        var options = [String]()
        if match {
            body = rest.prefix(0)
            destination = rest.prefix { $0 != "," }
            if rest.contains(",") { return String(localized: "兜底规则只需要目标策略。", table: "Rules") }
        } else if logic || regex {
            if outer {
                guard let last = rest.lastIndex(of: ",") else { return String(localized: "缺少目标。", table: "Rules") }
                body = rest[..<last].trimmedField
                destination = rest[rest.index(after: last)...]
            } else { body = rest.trimmedField }
        } else {
            let parts = rest.split(separator: ",", maxSplits: 4, omittingEmptySubsequences: false)
            body = parts[0].trimmedField
            if outer, parts.count > 1 { destination = parts[1] }
            options = parts.dropFirst(outer ? 2 : 1).map { String($0.trimmedField) }
        }
        let value = String(body)
        // Mihomo resolves LAN from the address alone, including SRC-GEOIP.
        if base == "GEOIP", value.lowercased() != "lan" { requiresGeodata = true }
        if depth == 0 {
            payload = value
            parameters = options
            if let name = destination?.trimmedField {
                target = String(name)
                targetRange = name.startIndex..<name.endIndex
            }
        }
        if kind == "RULE-SET", !body.isEmpty { providerRanges.append(body.startIndex..<body.endIndex) }
        if !match && body.isEmpty { return String(localized: "请填写匹配条件。", table: "Rules") }
        if outer && target.isEmpty { return kind == "SUB-RULE" ? String(localized: "请选择子规则。", table: "Rules") : String(localized: "请选择目标策略。", table: "Rules") }
        if !options.isEmpty {
            guard RuleSettings.ip.contains(kind) || kind == "IP-CIDR6" || kind == "RULE-SET",
                  options.allSatisfy({ $0 == "src" || $0 == "no-resolve" }),
                  Set(options).count == options.count else { return classical ? String(localized: "经典规则不填写出口，请检查附加参数。", table: "Rules") : String(localized: "附加参数重复或不适用，请检查逗号和参数。", table: "Rules") }
        }
        if logic { return predicates(body, kind: kind, depth: depth) }
        if scope == .source && outer && kind == "FINAL" { return nil }
        // The editor checks these fields. The core locates skipped inline rows.
        if scope == .compiledClassical {
            switch base {
            case "NETWORK", "IP-CIDR", "IP-SUFFIX", "IN-TYPE", "IN-USER", "IN-NAME": return nil
            default: break
            }
        }
        return RuleSettings.issue(kind, value)
    }

    private mutating func predicates(_ body: Substring, kind: String, depth: Int) -> String? {
        guard body.first == "(", body.last == ")" else { return String(localized: "逻辑条件需要完整的外层括号。", table: "Rules") }
        var rest = kind == "SUB-RULE" ? body : body.dropFirst().dropLast()
        var count = 0
        while !rest.isEmpty {
            guard rest.first == "(" else { return String(localized: "每个子条件都需要括号。", table: "Rules") }
            var level = 0
            guard let end = rest.firstIndex(where: { ch in
                if ch == "(" { level += 1 }
                if ch == ")" { level -= 1 }
                return level == 0
            }) else { return String(localized: "子条件括号未闭合。", table: "Rules") }
            let predicate = rest[..<end].dropFirst()
            if let error = parse(predicate, depth: depth + 1) { return error }
            count += 1
            rest = rest[rest.index(after: end)...].trimmedField
            if rest.isEmpty { break }
            guard rest.first == ",", rest.dropFirst().isEmpty == false else { return String(localized: "请用逗号分隔子条件。", table: "Rules") }
            rest = rest.dropFirst().trimmedField
        }
        if count == 0 { return String(localized: "至少需要一个子条件。", table: "Rules") }
        if (kind == "NOT" || kind == "SUB-RULE") && count != 1 { return String(localized: "此类型只能包含一个条件。", table: "Rules") }
        return nil
    }

    public func replacingTarget(_ name: String) -> String {
        guard let targetRange else { return raw }
        return raw.replacingCharacters(in: targetRange, with: name)
    }

    /// Ranges are relative to the original raw scalar. Copy each unmodified span once.
    package func replacing(target: String, providers: [String]) throws -> String {
        guard issue == nil, let targetRange, providers.count == providerRanges.count else { throw SourceIssue.stale }
        var result = ""
        var cursor = raw.startIndex
        for (range, replacement) in zip(providerRanges, providers) {
            result += raw[cursor..<range.lowerBound]
            result += replacement
            cursor = range.upperBound
        }
        result += raw[cursor..<targetRange.lowerBound]
        result += target
        result += raw[targetRange.upperBound...]
        return result
    }
}

private extension Substring {
    var trimmedField: Substring {
        var result = self
        while result.first == " " { result.removeFirst() }
        while result.last == " " { result.removeLast() }
        return result
    }
}
