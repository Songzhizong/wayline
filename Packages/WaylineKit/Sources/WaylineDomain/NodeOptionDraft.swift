import Foundation

/// Retain inactive fields only in this editor session. Empty strings remove keys
/// from the active YAML, including when the baseline came from an existing node.
public struct NodeOptionDraft {
    private var saved = [String: [String: String]]()
    public init() {}

    public mutating func change(_ key: String, to next: String, fields: inout [String: String]) {
        let settings = NodeSettings(fields["type"] ?? "")
        let prefix = settings.type + "/"
        let previous = fields[key] ?? ""
        guard previous != next else { return }
        func matching(_ prefix: String) -> [String] { fields.keys.filter { $0.hasPrefix(prefix) } }
        func suspend(_ name: String, _ keys: [String]) {
            saved[prefix + name] = fields.filter { keys.contains($0.key) }
            for field in keys where fields[field] != nil { fields[field] = "" }
        }
        func restore(_ name: String, defaults: [String: String] = [:]) {
            fields.merge(saved[prefix + name] ?? defaults) { _, value in value }
        }
        switch key {
        case "tls":
            if next == "false" {
                suspend(key, ["skip-cert-verify", "fingerprint", "name-cert-verify", "client-fingerprint",
                              settings.serverName, "alpn"] + matching("reality-opts."))
            } else { restore(key) }
        case "network":
            suspend("network/" + previous, matching(previous + "-opts."))
            restore("network/" + next)
        case "plugin":
            suspend("plugin/" + previous, matching("plugin-opts."))
            let mode = ["obfs": "http", "v2ray-plugin": "websocket"][next]
            restore("plugin/" + next, defaults: mode.map { ["plugin-opts.mode": $0] } ?? [:])
        case "obfs":
            suspend("obfs/" + previous, ["obfs-password", "obfs-min-packet-size", "obfs-max-packet-size"])
            restore("obfs/" + next)
        case "udp-over-tcp":
            if next == "false" { suspend(key, ["udp-over-tcp-version"]) } else { restore(key) }
        case "ssh-auth":
            if next == "key" { suspend("password", ["password"]); restore("key") }
            else { suspend("key", ["private-key", "private-key-passphrase"]); restore("password") }
            return
        case "tuic-auth":
            if next == "token" { suspend("uuid", ["uuid", "password"]); restore("token") }
            else { suspend("token", ["token"]); restore("uuid") }
            return
        default: break
        }
        fields[key] = next
    }
}

public enum NodeFlag: String {
    case enabled = "已开启", disabled = "已关闭", missing = "未配置", invalid = "无法识别"
    public init(_ value: String?) {
        switch value {
        case "true": self = .enabled
        case "false": self = .disabled
        case nil: self = .missing
        default: self = .invalid
        }
    }
}
