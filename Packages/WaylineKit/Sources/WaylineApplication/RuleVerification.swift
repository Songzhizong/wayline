import Foundation
import Network
import WaylineDomain

/// A connection filter describes a user's observation, never a prediction of Mihomo's decision.
public struct VerificationScope: Equatable {
    public var application: String?
    public var host = ""
    public var port: Int?
    public var transport: PersonalRule.Transport = .any

    public init() {}
    public init(_ row: Connection) {
        if row.process.bundle != nil || row.process.path != nil || row.process.name != nil { application = row.process.key }
        host = Self.normalized(row.sniffHost ?? row.host ?? row.ip ?? "")
        port = row.port > 0 ? row.port : nil
        transport = .init(rawValue: row.transport) ?? .any
    }

    private static func normalized(_ value: String) -> String {
        if value.contains(":"), let ip = IPv6Address(value) { return ip.debugDescription }
        return (value.hasSuffix(".") ? String(value.dropLast()) : value).lowercased()
    }

    public func contains(_ row: Connection) -> Bool {
        guard application == nil || application == row.process.key, port == nil || port == row.port,
              transport == .any || transport.rawValue == row.transport else { return false }
        if host.isEmpty { return true }
        let target = Self.normalized(host)
        return (row.sniffHost ?? row.host).map(Self.normalized) == target || row.ip.map(Self.normalized) == target
    }

    public func fits(_ rule: PersonalRule, processes: [Connection.Process]) -> Bool {
        if let port, !(1...65535).contains(port) { return false }
        let value = Self.normalized(host)
        if !host.isEmpty {
            guard !value.contains("/"), !value.hasPrefix("+."), !value.hasPrefix("*."),
                  (try? PersonalRule.validateAddress(value)) != nil else { return false }
        }
        return [rule].resolvedRules.contains { member in
            guard member.participatesInRouting, transport == .any || member.transport == .any || transport == member.transport else { return false }
            return RuleCoverage.accepts(member, processes: application.map { key in processes.filter { $0.key == key } },
                                        host: value, port: port)
        }
    }

    public static func suggestions(for rule: PersonalRule, from rows: [Connection]) -> [Connection] {
        let filters = [rule].resolvedRules.filter(\.participatesInRouting).map(RuleCoverage.filter)
        return Array(rows.lazy.filter { row in
            !row.isInternal && row.inbound != "Inner" && filters.contains { $0(row) == .related }
        }.prefix(80))
    }

    public init?(_ row: Connection, for rule: PersonalRule) {
        guard !row.isInternal, row.inbound != "Inner" else { return nil }
        self.init(row)
        if fits(rule, processes: [row.process]) { return }
        // The user may have selected the original host or the IP. Only use a
        // name or address actually present on the seed and allowed by the rule.
        for address in [row.host, row.ip].compactMap({ $0 }) {
            let candidate = Self.normalized(address)
            guard !candidate.isEmpty, candidate != host else { continue }
            host = candidate
            if fits(rule, processes: [row.process]) { return }
        }
        return nil
    }
}

public struct RuleVerification {
    public enum Finding: Equatable {
        case confirmed, otherRule, protection, otherOutlet, uncertainRule, uncertainOutlet, uncertainScope
        public var uncertain: Bool { self == .uncertainRule || self == .uncertainOutlet || self == .uncertainScope }
    }
    public enum Result { case observing, confirmed, partial, mismatch, empty, unknown, interrupted }
    public struct Record: Identifiable {
        public var id: UUID { row.id }
        public let row: Connection
        public let member: UUID?
        public let finding: Finding
    }
    public struct Counts {
        public private(set) var confirmed = 0, mismatch = 0, unknown = 0
        public var total: Int { confirmed + mismatch + unknown }
        public var result: Result {
            if total == 0 { return .empty }
            if confirmed == total { return .confirmed }
            if confirmed > 0 { return .partial }
            return mismatch == 0 ? .unknown : .mismatch
        }
        mutating func add(_ finding: Finding) {
            if finding.uncertain { unknown += 1 }
            else if finding == .confirmed { confirmed += 1 }
            else { mismatch += 1 }
        }
    }

    private struct Member {
        let id: UUID
        let matches: (Connection) -> RuleCoverage.Relevance

        init(_ rule: PersonalRule) {
            id = rule.id
            matches = RuleCoverage.filter(rule)
        }
    }

    public let revision: UUID
    public let session: Date
    public let start: Date
    public let scope: VerificationScope
    public let target: String
    private let memberTargets: [UUID: String]

    public func expectedTarget(for member: UUID?) -> String {
        member.flatMap { memberTargets[$0] } ?? target
    }
    private let members: [Member]
    private let ids: Set<UUID>
    private var seen = Set<UUID>()
    private var sampled = false
    private var previousBytes = [UUID: (Int, Int)]()
    public var previousCount: Int { previousBytes.count }
    public private(set) var hostCounts = [String: Counts]()
    public private(set) var memberExamples = [UUID: Record]()
    public private(set) var counts = Counts()
    public private(set) var memberCounts = [UUID: Counts]()
    public private(set) var records = [Record]()
    public private(set) var previous = [Connection]()
    public private(set) var previousTraffic = false
    public private(set) var example: Record?
    public private(set) var result = Result.observing
    public private(set) var incomplete = false
    public private(set) var hitSignal = false

    public init(rule: PersonalRule, target: String, memberTargets: [UUID: String] = [:], revision: UUID, session: Date, start: Date,
                scope: VerificationScope = .init(), existing: [Connection] = []) {
        self.start = start
        self.scope = scope
        self.revision = revision
        self.session = session
        self.target = target
        self.memberTargets = memberTargets
        members = [rule].resolvedRules.filter(\.participatesInRouting).map(Member.init)
        ids = Set(members.map(\.id))
        seen = Set(existing.map(\.id))
        for row in existing where row.session == session && scope.contains(row) { remember(row) }
    }

    private mutating func remember(_ row: Connection) {
        guard previousBytes[row.id] == nil, related(row) else { return }
        previousBytes[row.id] = (row.uploaded, row.downloaded)
        if previous.count < 50 { previous.append(row) }
    }

    public func related(_ row: Connection) -> Bool {
        !row.isInternal && row.inbound != "Inner" &&
            ((row.revision == revision && (row.ruleID.map(ids.contains) == true || !row.candidateRuleIDs.isDisjoint(with: ids))) ||
                members.contains { $0.matches(row) == .related })
    }

    private func classify(_ row: Connection) -> (UUID?, Finding)? {
        if let id = row.ruleID, ids.contains(id) {
            if row.protection { return (id, .protection) }
            let target = expectedTarget(for: id)
            if target == EffectiveConfiguration.Personal.otherTraffic {
                return (id, row.outletIDs.isEmpty ? .uncertainOutlet : .confirmed)
            }
            if row.outletIDs.contains(target) { return (id, .confirmed) }
            if !row.outletIDs.isEmpty { return (id, .otherOutlet) }
            return (id, .uncertainOutlet)
        }
        if !row.candidateRuleIDs.isDisjoint(with: ids) { return (nil, .uncertainRule) }
        var id: UUID?
        var possible = false
        for member in members {
            switch member.matches(row) {
            case .unrelated: continue
            case .possible: possible = true
            case .related:
                if id != nil { return (nil, otherRule(row)) }
                id = member.id
            }
        }
        if id == nil { return possible ? (nil, .uncertainScope) : nil }
        return (id, otherRule(row))
    }

    private func otherRule(_ row: Connection) -> Finding {
        guard row.origin != .unknown, row.candidates.isEmpty,
              row.origin != .personal || row.ruleID != nil else { return .uncertainRule }
        return .otherRule
    }

    public mutating func observe(_ rows: [Connection]) {
        guard result == .observing else { return }
        sampled = true
        if !previousTraffic && !previousBytes.isEmpty {
            previousTraffic = rows.contains { row in
                guard row.session == session, let old = previousBytes[row.id] else { return false }
                return row.uploaded > old.0 || row.downloaded > old.1
            }
        }
        for row in rows where !row.isInternal && row.inbound != "Inner" && row.session == session && !seen.contains(row.id) {
            guard seen.count < 50_000 else { incomplete = true; break }
            seen.insert(row.id)
            guard scope.contains(row) else { continue }
            if row.started < start {
                remember(row)
                continue
            }
            guard row.revision == revision, let (member, finding) = classify(row) else { continue }
            counts.add(finding)
            let record = Record(row: row, member: member, finding: finding)
            // Keep one actionable example even if a mismatch arrives after the detail limit.
            func prefer(to old: Record?) -> Bool {
                old == nil || (old?.finding == .confirmed && finding != .confirmed) ||
                    (old?.finding.uncertain == true && !finding.uncertain && finding != .confirmed)
            }
            if prefer(to: example) { example = record }
            if let member {
                memberCounts[member, default: Counts()].add(finding)
                if prefer(to: memberExamples[member]) { memberExamples[member] = record }
            }
            let host = row.sniffHost ?? row.hostName
            if hostCounts.count < 8 || hostCounts[host] != nil { hostCounts[host, default: Counts()].add(finding) }
            if records.count < 500 { records.append(record) }
        }
    }

    public mutating func missedSample() { if result == .observing { incomplete = true } }

    public mutating func finish(interrupted: Bool = false) {
        guard result == .observing else { return }
        if !sampled && !interrupted { incomplete = true }
        result = interrupted ? .interrupted : sampled ? counts.result : .unknown
    }

    public mutating func compareHits(before: [UUID: UInt64], after: [UUID: UInt64]) {
        guard result != .interrupted, scope == .init() else { return }
        hitSignal = ids.contains { id in
            guard let old = before[id], let new = after[id] else { return false }
            return new > old
        }
    }
}
