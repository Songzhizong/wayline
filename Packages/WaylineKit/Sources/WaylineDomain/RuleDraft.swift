import Foundation

/// Keep buffers local to the editor. Preserve the original spelling even after a form round trip.
public struct RuleDraft: Sendable {
    private struct Fields: Sendable {
        var original: ParsedRule
        var payload: String
        var parameters: [String]
        var type: String
        var destination: (type: String, parameters: [String])?
        var source: (type: String, parameters: [String])?

        init(_ rule: ParsedRule) {
            original = rule
            type = rule.type
            payload = rule.payload
            parameters = rule.parameters
        }
    }
    private var fields: Fields
    private var saved = [String: Fields]()
    public var target: String
    public var type: String { fields.type }
    public var base: String { RuleSettings.base(type) }
    public var payload: String {
        get { fields.payload }
        set { fields.payload = newValue }
    }
    public var source: Bool {
        get { (type != base && type.hasPrefix("SRC-")) || fields.parameters.contains("src") }
        set {
            guard source != newValue else { return }
            let key = base
            guard key == "RULE-SET" || RuleSettings.ip.contains(key) else { return }
            if newValue {
                fields.destination = (type, fields.parameters)
                let next = fields.source ?? (key == "RULE-SET" ? (key, ["src"]) : ("SRC-" + key, []))
                (fields.type, fields.parameters) = next
            } else {
                fields.source = (type, fields.parameters)
                (fields.type, fields.parameters) = fields.destination ?? (key, [])
            }
        }
    }
    public var noResolve: Bool {
        get { fields.parameters.contains("no-resolve") }
        set {
            guard !source else { return }
            fields.parameters = newValue ? ["no-resolve"] : []
        }
    }

    public init(_ raw: String = "DOMAIN-SUFFIX,,DIRECT") {
        let rule = ParsedRule(raw)
        fields = Fields(rule)
        target = rule.target
    }

    public mutating func select(_ key: String) {
        guard key != base else { return }
        saved[base] = fields
        let initial = key == "NETWORK" ? "TCP" : ""
        let raw = key == "MATCH" ? "MATCH,DIRECT" : "\(key),\(initial),DIRECT"
        fields = saved[key] ?? Fields(ParsedRule(raw))
    }

    public mutating func accept(_ rule: ParsedRule) throws {
        guard rule.formSupported else { throw SourceIssue.invalid(String(localized: "此类型请使用规则文本编辑。", table: "Rules")) }
        if let issue = rule.issue { throw SourceIssue.invalid(issue) }
        if rule.base != base { saved[base] = fields }
        fields = Fields(rule)
        target = rule.target
    }

    public var text: String {
        let old = fields.original
        if type == old.type, payload == old.payload, fields.parameters == old.parameters, old.targetRange != nil {
            return target == old.target ? old.raw : old.replacingTarget(target)
        }
        let columns = type == "MATCH" ? [type, target] : [type, payload, target] + fields.parameters
        return columns.joined(separator: ",")
    }

    public var fieldIssue: String? { serializationIssue ?? ParsedRule(text).issue }

    public var serializationIssue: String? {
        if !type.hasSuffix("-REGEX"), payload.contains(",") { return String(localized: "此匹配内容不能包含逗号。", table: "Rules") }
        if target.contains(",") || target != target.trimmingCharacters(in: .whitespaces) {
            return String(localized: "目标名称不能包含逗号或首尾空格。", table: "Rules")
        }
        let parsed = ParsedRule(text)
        if parsed.payload != payload || parsed.target != target { return String(localized: "请检查匹配内容和目标两侧的空格。", table: "Rules") }
        return nil
    }
}
