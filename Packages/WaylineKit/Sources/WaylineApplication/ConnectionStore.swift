import Foundation
import Observation
import WaylineDomain

extension Connection {
    public var destinationIP: String? {
        ip ?? host.flatMap { ServerRegion.isIP($0) ? $0 : nil }
    }

    public enum DestinationField { case domain, ip, address }

    public static func destinationList(_ rows: [Connection], field: DestinationField) -> String {
        var seen = Set<String>()
        return rows.compactMap { row -> String? in
            let value: String?
            switch field {
            case .domain: value = row.host.flatMap { ServerRegion.isIP($0) ? nil : $0 }
            case .ip: value = row.destinationIP
            case .address: value = row.host == nil && row.ip == nil ? nil : row.target
            }
            guard let value, !value.isEmpty, seen.insert(value.lowercased()).inserted else { return nil }
            return value
        }.joined(separator: "\n")
    }

    // Mihomo reports DomainKeyword for DOMAIN-KEYWORD, RuleSet for RULE-SET, etc.
    private static let ruleLabels = Dictionary(uniqueKeysWithValues: RuleSettings.labels.map {
        ($0.key.replacingOccurrences(of: "-", with: ""), $0.value)
    })

    public var ruleTitle: String {
        guard origin == .configuration || origin == .fallback || origin == .unknown else { return rule }
        switch rule {
        case "Match", "MATCH": return String(localized: "默认兜底")
        case "IPCIDR": return String(localized: "IP 地址段", table: "Connections")
        case "SubRules": return RuleSettings.labels["SUB-RULE"] ?? rule
        default: return Self.ruleLabels[rule.uppercased()] ?? rule
        }
    }

    public var ruleValue: String? {
        guard origin == .configuration || origin == .unknown, !ruleDetail.isEmpty else { return nil }
        switch rule {
        case "Domain", "DomainKeyword", "DomainSuffix", "DomainWildcard", "GeoIP", "GeoSite",
             "IPCIDR", "IPASN", "IPSuffix", "DstPort", "SrcPort", "Network", "InPort", "InType",
             "ProcessName", "ProcessNameWildcard", "DSCP": return ruleDetail
        case "RuleSet" where !ruleDetail.hasPrefix("wl_rp_"): return ruleDetail
        default: return nil
        }
    }
}

public struct ConnectionFilter: Equatable, Sendable {
    public var query = ""
    public var result: Connection.Result?
    public var origin: Connection.Origin?
    public var inbound: String?
    public var transport: String?
    public var application: String?
    public var ruleID: UUID?
    public var target: String?
    public var destinationIP: String?
    public var destinationPort: Int?
    public var exit: String?
    public var identified: Bool?
    public var failedOnly = false
    public var hideInternal = true
    public var startedSince: Date?
    public init() {}

    public mutating func toggleNewOnly() {
        startedSince = startedSince == nil ? .now : nil
    }

    public mutating func setHideInternal(_ hidden: Bool, in rows: [Connection]) {
        hideInternal = hidden
        guard hidden else { return }
        if origin == .kernel { origin = nil }
        if inbound == "Inner" { inbound = nil }
        if application == Connection.Process(isCore: true).key { application = nil }
        // Exit names and targets can be shared by application and internal connections.
        func internalOnly(_ matches: (Connection) -> Bool) -> Bool {
            rows.contains { $0.isInternal && matches($0) } && !rows.contains { !$0.isInternal && matches($0) }
        }
        if let exit, internalOnly({ $0.exit.name == exit }) { self.exit = nil }
        if let target, internalOnly({ $0.target == target }) { self.target = nil }
        if let destinationIP, internalOnly({ $0.destinationIP == destinationIP }) { self.destinationIP = nil }
        if let destinationPort, internalOnly({ $0.port == destinationPort }) { self.destinationPort = nil }
    }

    public func includesInTab(_ row: Connection) -> Bool {
        if let startedSince, row.started < startedSince { return false }
        return !hideInternal || !row.isInternal
    }

    public func tabCount(_ rows: [Connection]) -> Int {
        rows.count(where: includesInTab)
    }

    public func matches(_ row: Connection, ignoringResult: Bool = false) -> Bool {
        let process = row.process
        guard includesInTab(row),
              ignoringResult || result == nil || row.exit.result == result,
              origin == nil || row.origin == origin, inbound == nil || row.inbound == inbound,
              transport == nil || row.transport == transport, application == nil || process.key == application,
              ruleID == nil || row.ruleID == ruleID,
              destinationIP == nil || row.destinationIP == destinationIP,
              destinationPort == nil || row.port == destinationPort,
              target == nil || row.target == target, exit == nil || row.exit.name == exit,
              identified == nil || (!row.isInternal && identified == (process.app != nil)), !failedOnly || row.failure != nil
        else { return false }
        guard !query.isEmpty else { return true }
        let fields = [process.label, process.name, process.bundleID, process.path, process.pid.map(String.init), row.target,
                      row.ip, row.rule, row.ruleTitle, row.ruleDetail, row.origin.rawValue, row.exit.name, row.exit.group,
                      row.transport, row.inbound, row.failure]
        if row.relayPaths.contains(where: {
            $0.chain?.localizedCaseInsensitiveContains(query) == true || $0.finalNode?.localizedCaseInsensitiveContains(query) == true
        }) { return true }
        return (fields.compactMap { $0 } + row.exit.hops + row.candidates).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

public struct ConnectionContext {
    public let start: Date
    public let capture: CaptureMode?
    public let mode: RoutingMode
    public let profile: String
    public let revision: UUID
    public let rules: [PersonalRule]
    public let lan: Bool
    public let listeners: ProxySettings
    public let primary: Connection.Exit
    public let resolve: (PersonalRule.Exit) -> Connection.Exit
    public init(start: Date, capture: CaptureMode?, mode: RoutingMode, profile: String, revision: UUID,
                rules: [PersonalRule], lan: Bool, listeners: ProxySettings = .init(), primary: Connection.Exit,
                resolve: @escaping (PersonalRule.Exit) -> Connection.Exit) {
        self.start = start
        self.capture = capture
        self.mode = mode
        self.profile = profile
        self.revision = revision
        self.rules = rules
        self.lan = lan
        self.listeners = listeners
        self.primary = primary
        self.resolve = resolve
    }
}

@MainActor public protocol ConnectionFeed: AnyObject {
    func sample(_ context: ConnectionContext, at date: Date) -> [Connection]
    func close(_ ids: Set<UUID>)
}

@Observable @MainActor public final class ConnectionStore {
    public private(set) var sampledAt = Date()
    public private(set) var active = [Connection]()
    public private(set) var recent = [Connection]()
    public var overviewConnections: [Connection] {
        (active + recent).filter { !$0.isInternal }
    }

    private let feed: (any ConnectionFeed)?
    @ObservationIgnored public var requestClose: ((Set<UUID>) -> Void)?
    public init() { feed = nil }
    public init(feed: any ConnectionFeed) { self.feed = feed }

    public func update(_ context: ConnectionContext?, at date: Date = .now) {
        guard let feed else { return }
        let snapshot = context.map { feed.sample($0, at: date) } ?? []
        publish(snapshot, at: date)
    }

    public func publish(_ snapshot: [Connection], at date: Date = .now) {
        sampledAt = date
        let remaining = Set(snapshot.map(\.id))
        archive(active.filter { !remaining.contains($0.id) }, at: date)
        active = snapshot.filter { $0.ended == nil }
        archive(snapshot.filter { $0.ended != nil }, at: date)
    }

    /// Only close captured IDs. A refreshed list must never expand a pending confirmation.
    public func close(_ ids: Set<UUID>, at date: Date = .now) {
        let rows = active.filter { ids.contains($0.id) }
        guard !rows.isEmpty else { return }
        guard let feed else { requestClose?(Set(rows.map(\.id))); return }
        feed.close(Set(rows.map(\.id)))
        archive(rows, at: date)
        active.removeAll { ids.contains($0.id) }
    }

    private func archive(_ rows: [Connection], at date: Date) {
        recent.removeAll { date.timeIntervalSince($0.ended ?? date) > 1800 }
        guard !rows.isEmpty else { return }
        recent.insert(contentsOf: rows.map { row in
            var item = row
            item.ended = item.ended ?? date
            item.up = 0
            item.down = 0
            return item
        }, at: 0)
        recent = Array(recent.prefix(500))
    }

    public func clear() { recent.removeAll() }
}
