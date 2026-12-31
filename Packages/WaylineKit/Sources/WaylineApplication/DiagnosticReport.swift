import Foundation
import WaylineDomain

/// A frozen session projection. Never serialize the source object or a log line.
public struct DiagnosticReport: Sendable, Identifiable {
    public let id = UUID()
    public let text: String

    public init(events: [LogEvent], source: ConfigurationCatalog?, groups: [String: ProxyGroup],
                settings: AppSettings, selected: RoutingMode, running: RoutingMode?,
                systemProxy: Bool, tun: Bool, dns: Bool, coreVersion: String?) {
        func flag(_ value: Bool) -> String { value ? "on" : "off" }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let levels = settings.advanced
        let versionLabel = coreVersion.map {
            $0.wholeMatch(of: /v?[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}/) != nil ? $0 : "?"
        }
        var profiles = [UUID: Int]()
        func profile(_ id: UUID?) -> String {
            guard let id else { return "—" }
            let n = profiles[id] ?? (profiles.count + 1)
            profiles[id] = n
            return "C\(n)"
        }
        var lines = ["Wayline Diagnostics / 1", "", "Current state at export time (may differ from the incident)",
                     "Wayline \(version) (\(build)) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(arch)",
                     "Mihomo " + (versionLabel ?? "Simulation, network capture is off"),
                     "Selected mode  \(selected)    Running mode  \(running.map { String(describing: $0) } ?? "—")",
                     "System proxy \(flag(systemProxy)) · TUN \(flag(tun)) · DNS protection \(flag(dns)) · IPv6 (Settings) \(flag(settings.kernel.ipv6))",
                     "Log levels  App \(levels.appLevel.rawValue) · Mihomo \(levels.kernelLevel.rawValue)",
                     "", "Current source structure · \(profile(source?.id))"]
        if let source {
            let summary = source.summary
            lines.append((source.local ? "Local configuration" : "Subscription") + " · Standalone nodes \(summary.nodes) · Proxy groups \(summary.groups) · Rules \(summary.rules)")
            lines.append("proxy-providers \(summary.proxyProviders) · rule-providers \(summary.ruleProviders)")
            for (i, row) in source.definitions.enumerated() {
                let fields = row.values
                let use = GroupSettings.list(fields["use"]).count
                let all = GroupSettings.includes("include-all-providers", fields)
                guard use > 0 || all else { continue }
                let fallback: String
                switch fields["empty-fallback"] {
                case nil, "": fallback = "Unspecified"
                case "DIRECT": fallback = "DIRECT"
                case "REJECT": fallback = "REJECT"
                case "REJECT-DROP": fallback = "REJECT-DROP"
                case "COMPATIBLE": fallback = "COMPATIBLE"
                default: fallback = "Custom"
                }
                let filter = flag(fields["filter"]?.isEmpty == false)
                var line = "Proxy group \(i + 1) · use \(use) · include-all \(flag(fields["include-all"] == "true")) · include-all-providers \(flag(all)) · filter \(filter) · empty-fallback \(fallback)"
                if let id = fields["id"], let group = groups[id] {
                    line += " · Last observed members \(group.members.count)"
                    if group.providerFailure { line += " · Provider load failed" }
                }
                lines.append(line)
            }
        } else {
            lines.append("Current source unavailable")
        }

        var resources = [UUID: Int]()
        var attempts = [UUID: Int]()
        var timeline = [String]()
        var lastFailure: String?
        var omitted = 0
        var lastIncident: String?
        let origin = events.first?.date ?? .now
        for event in events {
            let detail = event.reportLabel ?? (event.isMihomo ? Self.kernelReason(event.message) : nil)
            if detail == nil { omitted += 1 }
            guard detail != nil || event.level.rawValue >= LogLevel.warning.rawValue else { continue }
            let elapsed = String(format: "%+.3f", locale: Locale(identifier: "en_US_POSIX"), event.date.timeIntervalSince(origin))
            var line = "\(elapsed)s [\(event.source) · \(event.level) · \(event.category)] "
            if let id = event.operation, event.reportState != nil || !event.steps.isEmpty {
                let n = attempts[id] ?? (attempts.count + 1)
                attempts[id] = n
                line += "Apply #\(n) · "
            }
            if let id = event.resource {
                let number = resources[id] ?? (resources.count + 1)
                resources[id] = number
                line += "Resource \(number) · "
            }
            line += detail ?? "Message omitted"
            if event.level.rawValue >= LogLevel.warning.rawValue, detail != nil { lastFailure = line }
            if let state = event.reportState {
                line += "\n  Selected \(profile(state.selected)) (\(state.mode)) · last verified \(profile(state.verified)) (\(state.lastMode.map { String(describing: $0) } ?? "—"))"
                line += " · system proxy \(flag(state.system)) · TUN \(flag(state.tun)) · DNS protection \(flag(state.dns))"
            }
            if !event.steps.isEmpty {
                line += "\n  Attempt steps (elapsed from apply, provider evidence received at handshake)"
                for step in event.steps { line += "\n    " + step }
            }
            if event.level.rawValue >= LogLevel.error.rawValue, event.reportState != nil {
                lastIncident = line.split(separator: "\n").prefix(2).joined(separator: "\n")
            }
            timeline.append(line)
        }
        if let lastIncident {
            lines.insert(contentsOf: ["Latest runtime failure with captured state", lastIncident, ""], at: 2)
        } else {
            lines.insert(contentsOf: ["Latest identified warning or error", lastFailure ?? "No identifiable warnings or errors", ""], at: 2)
        }
        lines += ["", "Session timeline", "Times are relative to the first retained event in this session. Log levels, clearing and capacity limits can leave gaps.",
                  "C = source. P = provider and G = group within one core process. Configured proxy does not prove the actual route.",
                  "Retained events \(events.count) · Message omitted \(omitted)"]
        if timeline.isEmpty { lines.append("No events to display") }
        lines += timeline
        text = lines.joined(separator: "\n")
    }

    // Only return constants and validated status numbers, never substrings of vendor logs.
    private static func kernelReason(_ message: String) -> String? {
        if message.hasPrefix("[Provider] ") {
            if let detail = RuntimeTrace.provider(message) { return detail }
            let reason = message.dropFirst("[Provider] ".count)
            switch reason {
            case "download", "timeout", "EOF", "size_limit", "dns", "connection_refused", "file_read", "content":
                return "proxy_provider · " + reason
            default:
                if reason.hasPrefix("HTTP "), let code = Int(reason.dropFirst(5)), (100...599).contains(code),
                   reason == "HTTP \(code)" { return "proxy_provider · HTTP \(code)" }
                return nil
            }
        }
        for suffix in ["i/o timeout", "context deadline exceeded", "connection refused", "no such host",
                       "connection reset by peer", "EOF", "unexpected EOF", "network is unreachable",
                       "no route to host", "broken pipe", "connection timed out", "tls: handshake failure",
                       "x509: certificate signed by unknown authority", "context canceled", "operation timed out"] {
            if message.hasSuffix(": " + suffix) { return suffix }
        }
        return nil
    }
}
