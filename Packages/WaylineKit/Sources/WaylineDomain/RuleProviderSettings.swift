import Foundation

public enum RuleProviderSettings {
    public static let sources = ["http", "file", "inline"]
    public static let behaviors = ["domain", "ipcidr", "classical"]
    public static let labels = ["http": String(localized: "远程下载"), "file": String(localized: "本地文件"), "inline": String(localized: "内联规则", table: "Subscriptions"),
                                "domain": String(localized: "域名"), "ipcidr": String(localized: "IP 地址范围"), "classical": String(localized: "经典规则", table: "Subscriptions")]
    public static let defaults = ["type":"http", "behavior":"domain", "format":"yaml", "interval":"86400"]
    public static func formats(_ behavior: String) -> [String] {
        behavior == "classical" ? ["yaml", "text"] : ["yaml", "text", "mrs"]
    }
    package static let http = ["url", "interval", "size-limit", "header", "proxy"]
    package static let file = ["path", "format", "path-in-bundle"]
    package static let specific = http + file + ["payload"]
    package static func keys(_ type: String) -> [String] {
        switch type {
        case "http": specific
        case "file": file + ["payload"]
        default: ["payload"]
        }
    }

    public static func incompatible(_ fields: [String:String]) -> String? {
        let type = fields["type"] ?? ""
        guard sources.contains(type), let behavior = fields["behavior"], behaviors.contains(behavior) else {
            return String(localized: "请检查来源类型和匹配方式。", table: "Subscriptions")
        }
        let format = fields["format"] ?? "yaml"
        guard ["yaml", "text", "mrs"].contains(format) else { return String(localized: "文件格式无效。", table: "Subscriptions") }
        if type != "inline", !formats(behavior).contains(format) { return String(localized: "经典规则不能使用 MRS 文件。", table: "Subscriptions") }
        for key in specific where fields[key] != nil && !keys(type).contains(key) {
            if key == "format" && type == "inline" { continue }
            return String(localized: "当前来源不使用 \(key)，请移除该字段。", table: "Subscriptions")
        }
        return nil
    }

    public static func normalizedPath(_ path: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.hasSuffix("/"),
              !path.contains("://"), !path.contains(where: { $0.isNewline || $0 == "\0" }) else { return nil }
        var parts = [Substring]()
        for part in path.split(separator: "/") where part != "." {
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else { parts.append(part) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    public static func lines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    public struct Report: Sendable {
        public private(set) var count = 0, errors = 0, duplicates = 0
        public private(set) var examples: [(line: Int, message: String)] = []
        public init() {}

        public static func check(_ text: String, behavior: String) throws -> Self {
            var report = Self()
            var seen = Set<Substring>()
            for (i, line) in RuleProviderSettings.lines(text).enumerated() {
                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                if line.allSatisfy(\.isWhitespace) { continue }
                report.count += 1
                if !seen.insert(line).inserted { report.duplicates += 1 }
                if let issue = RuleProviderSettings.issue(String(line), behavior: behavior) {
                    report.errors += 1
                    if report.examples.count < 4 { report.examples.append((i + 1, issue)) }
                }
            }
            return report
        }
    }

    static func issue(_ value: String, behavior: String) -> String? {
        if value.hasPrefix("- ") || value == "payload:" { return String(localized: "每行只填写内容，不带 YAML 列表符号。", table: "Subscriptions") }
        switch behavior {
        case "ipcidr": return RuleSettings.issue("IP-CIDR", value)
        case "classical": return ParsedRule(value, context: .classical).issue
        default:
            let labels = value.split(separator: ".", omittingEmptySubsequences: false)
            guard !value.isEmpty, !value.hasSuffix("."), !value.contains(where: {
                $0.isWhitespace || $0.isNewline || "/,:?#\0".contains($0)
            }) else { return String(localized: "请输入域名，不含协议、端口、路径或尾点。", table: "Subscriptions") }
            for (i, label) in labels.enumerated() {
                if i > 0 && label.isEmpty { return String(localized: "域名包含空的名称段。", table: "Subscriptions") }
                if label.contains("+") && !(i == 0 && label == "+" && labels.count > 1) {
                    return String(localized: "+ 仅可用于 +.example.org 形式。", table: "Subscriptions")
                }
                if label.contains("*") && label != "*" { return String(localized: "* 必须独占一个域名段。", table: "Subscriptions") }
            }
            return nil
        }
    }
}

/// Inactive source fields stay in memory only. A behavior's list belongs to that source.
public struct RuleProviderDraft {
    private var sources = [String: [String:String]]()
    private var lists = [String: String]()
    private var formats = [String: String]()
    public init() {}

    public mutating func change(_ key: String, to next: String, fields: inout [String:String]) {
        let type = fields["type"] ?? "", behavior = fields["behavior"] ?? ""
        guard fields[key] != next else { return }
        guard key == "type" || key == "behavior" else { fields[key] = next; return }
        let old = type + "/" + behavior
        lists[old] = fields["payload"] ?? ""
        formats[old] = fields["format"]
        if key == "type" {
            sources[type] = fields.filter { RuleProviderSettings.specific.contains($0.key) }
            for name in RuleProviderSettings.specific { fields[name] = "" }
            let saved = sources[next] ?? (next == "http" ? ["interval":"86400"] : [:])
            fields.merge(saved) { _, value in value }
        }
        let newType = key == "type" ? next : type
        let newBehavior = key == "behavior" ? next : behavior
        let destination = newType + "/" + newBehavior
        fields["payload"] = lists[destination] ?? ""
        if newType != "inline" {
            let format = formats[destination] ?? fields["format"] ?? "yaml"
            fields["format"] = RuleProviderSettings.formats(newBehavior).contains(format) ? format : "yaml"
        }
        fields[key] = next
    }
}
