import Foundation
import Synchronization
import WaylineDomain

/// Captured before cleanup. The selected source can differ from the last verified one.
public struct DiagnosticState: Sendable {
    let selected, verified: UUID?
    let mode: RoutingMode
    let lastMode: RoutingMode?
    let system, tun, dns: Bool

    public init(selected: UUID?, verified: UUID?, mode: RoutingMode, lastMode: RoutingMode?,
                system: Bool, tun: Bool, dns: Bool) {
        self.selected = selected
        self.verified = verified
        self.mode = mode
        self.lastMode = lastMode
        self.system = system
        self.tun = tun
        self.dns = dns
    }
}

/// One apply attempt, inherited by RuntimeSession's install and rollback tasks.
/// No logging actor hops on the startup path. Only closed labels enter the journal.
public final class RuntimeTrace: Sendable {
    @TaskLocal public static var current: RuntimeTrace?
    private let entries = Mutex<[String]>([])
    private let start = ContinuousClock.now
    public init() {}

    var steps: [String] { entries.withLock { $0 } }

    private func add(_ label: String, at time: ContinuousClock.Instant = .now) {
        let duration = start.duration(to: time).components
        let ms = duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
        entries.withLock {
            if $0.count < 96 { $0.append("+\(ms)ms \(label)") }
            else if $0.count == 96 { $0.append("Further steps omitted") }
        }
    }

    package func record(_ label: StaticString) { add(label.description) }

    package func exit(signal: Bool, status: Int32) {
        guard (0...255).contains(status) else { return }
        add((signal ? "coreSignal " : "coreExit ") + String(status))
    }

    package func startupFailure(code: String?, providers: [String]) {
        let received = ContinuousClock.now
        for line in providers {
            if let detail = Self.provider(line) { add(detail, at: received) }
        }
        switch code {
        case "workspace_failed", "unsupported_core", "parent_missing", "invalid_input", "unsafe_runtime",
             "invalid_authentication", "invalid_port", "listener_required", "controller_failed", "listener_failed",
             "tun_failed", "dns_grant_failed", "output_failed", "provider_failed", "provider_selection":
            if let code { add("coreRejected · " + code, at: received) }
        default: add("coreRejected", at: received)
        }
    }

    // Validate the entire message, including numeric aliases. Never accept arbitrary log text.
    static func provider(_ line: String) -> String? {
        guard line.hasPrefix("[Provider] ") else { return nil }
        let value = line.dropFirst("[Provider] ".count)
        guard let space = value.firstIndex(of: " "),
              value[..<space].wholeMatch(of: /P[1-9][0-9]{0,8}/) != nil else { return nil }
        let detail = value[value.index(after: space)...]
        switch detail {
        case "cache_missing", "cache_hit", "cache_unusable", "file_read_started", "file_read_ok", "download_ok",
             "failed download", "failed timeout", "failed EOF", "failed size_limit", "failed dns",
             "failed connection_refused", "failed connection_reset", "failed network_unreachable",
             "failed host_unreachable", "failed file_read", "failed content", "failed cache_write", "failed cache_content":
            break
        default:
            guard detail.wholeMatch(of: /download_started configured_proxy (?:default|named|direct)/) != nil ||
                    detail.wholeMatch(of: /(?:download_ok|failed) HTTP [1-5][0-9]{2}/) != nil ||
                    detail.wholeMatch(of: /members [0-9]{1,8} group G[1-9][0-9]{0,8} (?:Selector|URLTest|Fallback|LoadBalance|Relay) members [0-9]{1,8} fallback (?:custom|Direct|Reject|RejectDrop|Compatible)/) != nil
            else { return nil }
        }
        return "proxy_provider · " + value
    }
}
