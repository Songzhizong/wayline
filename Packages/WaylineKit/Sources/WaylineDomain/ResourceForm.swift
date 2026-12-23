extension ResourceKind {
    /// Compare the values shown by the form without rewriting the saved YAML.
    public func formChanged(_ fields: [String: String], from original: [String: String]) -> Bool {
        func value(_ fields: [String: String], _ key: String) -> String {
            let raw = fields[key] ?? ""
            if !raw.isEmpty { return raw }
            switch self {
            case .nodes:
                if ["udp", "tls", "skip-cert-verify", "udp-over-tcp", "plugin-opts.tls", "plugin-opts.mux",
                    "plugin-opts.skip-cert-verify", "reduce-rtt", "disable-sni", "tfo", "mptcp"].contains(key) {
                    return "false"
                }
            case .groups:
                if key == "lazy" { return "true" }
                if ["disable-udp", "hidden", "include-all", "include-all-proxies", "include-all-providers"].contains(key) {
                    return "false"
                }
            case .proxyProviders:
                if key == "health-check.lazy" { return "true" }
                if key == "health-check.enable" || key == "clearDialer" { return "false" }
                if key == "payloadCount" { return "0" }
            case .ruleProviders:
                if key == "size-limit" || key == "interval" { return "0" }
            case .rules: break
            }
            return ""
        }
        return Set(fields.keys).union(original.keys).contains { value(fields, $0) != value(original, $0) }
    }
}
