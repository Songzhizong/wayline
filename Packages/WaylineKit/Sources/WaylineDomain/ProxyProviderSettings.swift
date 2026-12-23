import Foundation

public enum ProxyProviderSettings {
    public static let sources = ["http", "file", "inline"]
    public static let labels = ["http":"HTTP", "file":String(localized: "文件", table: "Subscriptions"), "inline":String(localized: "内联", table: "Subscriptions")]
    public static let ipVersions = ["dual", "ipv4", "ipv6", "ipv4-prefer", "ipv6-prefer"]
    public static let protocols = NodeSettings.protocols + [
        "ssr", "snell", "hysteria", "wireguard", "ssh", "mieru", "shadowquic", "sudoku",
        "gost-relay", "direct", "dns", "reject", "rematch", "masque", "trusttunnel", "openvpn",
        "tailscale", "zerotier", "easytier"
    ]
    package static let http = ["url", "proxy", "header", "interval", "size-limit"]
    public static func incompatible(_ fields: [String:String]) -> String? {
        guard let type = fields["type"], sources.contains(type) else { return String(localized: "请在 YAML 中指定有效的集合来源类型。", table: "Subscriptions") }
        if type != "http", let key = http.first(where: { fields[$0] != nil }) {
            return String(localized: "当前来源不使用 \(key)，请在 YAML 中核对。", table: "Subscriptions")
        }
        if type == "inline", fields["path"] != nil { return String(localized: "内联集合不使用文件路径。", table: "Subscriptions") }
        return nil
    }

    public static func intervalLabel(_ raw: String?) -> String {
        guard let raw, let seconds = Int(raw), seconds > 0 else { return String(localized: "不定时更新", table: "Subscriptions") }
        for (unit, label) in [(86400,String(localized: "天")), (3600,String(localized: "小时")), (60,String(localized: "分钟")), (1,String(localized: "秒"))] where seconds.isMultiple(of: unit) {
            return String(localized: "每 \(seconds / unit) \(label)更新", table: "Subscriptions")
        }
        return String(localized: "不定时更新", table: "Subscriptions")
    }

    public struct Replacement: Codable, Sendable, Equatable {
        public var pattern, target: String
        public init(pattern: String = "", target: String = "") { self.pattern = pattern; self.target = target }

        public static func decode(_ text: String?) -> [Self] {
            guard let text else { return [] }
            return (try? JSONDecoder().decode([Self].self, from: Data(text.utf8))) ?? []
        }
        public static func field(_ rows: [Self]) -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard !rows.isEmpty, let data = try? encoder.encode(rows) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// Only the active source is serialized. Empty edits remove fields from the original mapping.
public struct ProxyProviderDraft {
    private var saved = [String:[String:String]]()
    public init() {}

    public mutating func select(_ type: String, fields: inout [String:String]) {
        guard let previous = fields["type"], previous != type else { return }
        let keys = ProxyProviderSettings.http + ["path", "payload", "payloadCount"]
        saved[previous] = fields.filter { keys.contains($0.key) }
        for key in keys { fields[key] = saved[type]?[key] ?? "" }
        fields["type"] = type
    }

    public static func edits(_ fields: [String:String], from baseline: [String:String]) -> [String:String] {
        var changes = fields.filter { baseline[$0.key] != $0.value }
        if changes["clearDialer"] != nil {
            changes["override.dialer-proxy"] = fields["override.dialer-proxy"] ?? ""
        }
        if changes["type"] != nil {
            // Even when text matches the previous source, the newly selected
            // path or payload belongs to the destination draft.
            for key in ProxyProviderSettings.http + ["path", "payload"] {
                changes[key] = fields[key] ?? ""
            }
        }
        return changes
    }

    public mutating func clearDialer(_ clear: Bool, fields: inout [String:String]) {
        let key = "override.dialer-proxy"
        if clear {
            saved["dialer"] = [key:fields[key] ?? ""]
            fields[key] = ""
            fields["clearDialer"] = "true"
        } else {
            fields[key] = saved.removeValue(forKey: "dialer")?[key] ?? ""
            fields["clearDialer"] = "false"
        }
    }

    public mutating func checkHealth(_ enabled: Bool, fields: inout [String:String]) {
        let keys = ["health-check.url", "health-check.interval", "health-check.timeout",
                    "health-check.lazy", "health-check.expected-status"]
        if enabled {
            if let old = saved.removeValue(forKey: "health-check") { fields.merge(old) { _, value in value } }
        } else {
            saved["health-check"] = fields.filter { keys.contains($0.key) }
            for key in keys where fields[key] != nil { fields[key] = "" }
        }
        fields["health-check.enable"] = String(enabled)
    }

    public var backup: (String,String)? {
        for source in ["http", "file"] {
            if let payload = saved[source]?["payload"], !payload.isEmpty { return (payload, saved[source]?["payloadCount"] ?? "0") }
        }
        return nil
    }

    public static func sequence(_ fragments: [String]) -> String {
        fragments.map { yaml in
            yaml.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
                ($0.offset == 0 ? "- " : "  ") + $0.element
            }.joined(separator: "\n")
        }.joined(separator: "\n")
    }
}
