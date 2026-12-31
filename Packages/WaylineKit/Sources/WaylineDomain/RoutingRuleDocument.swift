import Foundation
import Network

// A silently ignored condition could turn an application + destination rule into an
// application-wide rule. Check the wire keys before Codable drops unknown fields.
private struct RuleField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private extension Decoder {
    func ruleFields<Key: CodingKey>(_ type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let raw = try container(keyedBy: RuleField.self)
        for key in raw.allKeys {
            guard Key(stringValue: key.stringValue) != nil, try !raw.decodeNil(forKey: key) else { throw SourceIssue.stale }
        }
        return try container(keyedBy: type)
    }
}

/// The wire format is independent of the editor's text fields and of Swift's enum encoding.
public struct RoutingAddress: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case domain, domainSuffix, subdomains, ip, cidr }
    public let type: Kind
    public let value: String

    package init(_ text: String) throws {
        try PersonalRule.validateAddress(text)
        if text.hasPrefix("+.") { type = .domainSuffix; value = String(text.dropFirst(2)) }
        else if text.hasPrefix("*.") { type = .subdomains; value = String(text.dropFirst(2)) }
        else if text.contains("/") { type = .cidr; value = text }
        else if IPv4Address(text) != nil || IPv6Address(text) != nil { type = .ip; value = text }
        else { type = .domain; value = text }
    }

    public var text: String {
        switch type {
        case .domainSuffix: "+." + value
        case .subdomains: "*." + value
        default: value
        }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.ruleFields(CodingKeys.self)
        type = try fields.decode(Kind.self, forKey: .type)
        value = try fields.decode(String.self, forKey: .value)
        guard try Self(text) == self else { throw SourceIssue.stale }
    }
}

/// A single codec for Data/personal-rules.json and the rules in a portable backup.
package struct RoutingRuleDocument: Codable, Sendable {
    package let storeID: UUID
    package let set: PersonalRuleSet

    package init(_ set: PersonalRuleSet, id: UUID) {
        self.storeID = id
        self.set = set
    }

    private enum Keys: String, CodingKey { case version, storeID, revision, blocklist, items }
    private struct Blocklist: Codable {
        var enabled: Bool
        var addresses: [RoutingAddress]

        init(_ preset: PersonalRule) throws {
            enabled = preset.enabled
            addresses = try preset.addresses.map(RoutingAddress.init)
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            enabled = try fields.decode(Bool.self, forKey: .enabled)
            addresses = try fields.decode([RoutingAddress].self, forKey: .addresses)
        }
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.ruleFields(Keys.self)
        let version = try fields.decode(Int.self, forKey: .version)
        guard (3...4).contains(version) else { throw SourceIssue.stale }
        storeID = try fields.decode(UUID.self, forKey: .storeID)
        let revision = try fields.decode(UUID.self, forKey: .revision)
        let list = try fields.decode(Blocklist.self, forKey: .blocklist)
        var preset = PersonalRule.defaultBlocklist
        preset.enabled = list.enabled
        preset.addresses = list.addresses.map(\.text)
        var rows = preset == .defaultBlocklist ? [] : [preset]
        var ids: Set<UUID> = [PersonalRule.blocklistID]
        for item in try fields.decode([Item].self, forKey: .items) {
            let row = try item.rule(member: false, version: version)
            guard ids.insert(row.id).inserted, row.issue == nil else { throw SourceIssue.stale }
            for child in row.members {
                guard ids.insert(child.id).inserted else { throw SourceIssue.stale }
            }
            rows.append(row)
        }
        set = PersonalRuleSet(revision: revision, rules: rows)
    }

    package func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        let custom = set.rules.contains { $0.groupedRules?.contains(where: \.hasCustomExit) == true }
        try fields.encode(custom ? 4 : 3, forKey: .version)
        try fields.encode(storeID, forKey: .storeID)
        try fields.encode(set.revision, forKey: .revision)
        let preset = set.rules.first(where: \.supportsQuickBlock) ?? .defaultBlocklist
        try fields.encode(Blocklist(preset), forKey: .blocklist)
        try fields.encode(set.rules.filter { !$0.supportsQuickBlock }.map { try Item($0, member: false) }, forKey: .items)
    }

    private struct Item: Codable {
        enum Kind: String, Codable { case group, rule }
        var type: Kind?
        let id: UUID
        let name: String
        let enabled: Bool
        var outbound: Outbound?
        var match: Match?
        var rules: [Item]?

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            type = try fields.decodeIfPresent(Kind.self, forKey: .type)
            id = try fields.decode(UUID.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            enabled = try fields.decode(Bool.self, forKey: .enabled)
            outbound = try fields.decodeIfPresent(Outbound.self, forKey: .outbound)
            match = try fields.decodeIfPresent(Match.self, forKey: .match)
            rules = try fields.decodeIfPresent([Item].self, forKey: .rules)
        }

        init(_ row: PersonalRule, member: Bool) throws {
            id = row.id
            name = row.name
            enabled = row.enabled
            if !member || row.hasCustomExit {
                guard let exit = row.exit else { throw SourceIssue.stale }
                if !member { type = row.isGroup ? .group : .rule }
                outbound = Outbound(exit)
            }
            if row.isGroup { rules = try row.members.map { try Item($0, member: true) } }
            else { match = try Match(row) }
        }

        func rule(member: Bool, version: Int) throws -> PersonalRule {
            guard member == (type == nil),
                  member ? (outbound == nil || version >= 4) : outbound != nil else { throw SourceIssue.stale }
            var row = PersonalRule(id: id)
            row.name = name
            row.enabled = enabled
            row.exit = try outbound?.exit()
            row.hasCustomExit = member && outbound != nil
            if type == .group {
                guard match == nil, let rules else { throw SourceIssue.stale }
                row.members = try rules.map { try $0.rule(member: true, version: version) }
            } else {
                guard rules == nil, let match else { throw SourceIssue.stale }
                try match.apply(to: &row)
            }
            return row
        }
    }

    private struct Outbound: Codable {
        enum Kind: String, Codable { case defaultProxy, configurationGroup, direct, reject, unassigned, personal, sourceNode }
        let type: Kind
        var id: UUID?
        var sourceID: UUID?
        var name: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            type = try fields.decode(Kind.self, forKey: .type)
            id = try fields.decodeIfPresent(UUID.self, forKey: .id)
            sourceID = try fields.decodeIfPresent(UUID.self, forKey: .sourceID)
            name = try fields.decodeIfPresent(String.self, forKey: .name)
        }

        init(_ exit: PersonalRule.Exit) {
            switch exit {
            case .defaultProxy: type = .defaultProxy
            case .configurationGroup(let source, let value): type = .configurationGroup; sourceID = source; name = value
            case .direct: type = .direct
            case .reject: type = .reject
            case .unassigned: type = .unassigned
            case .personal(let value): type = .personal; id = value
            case .node(let source, let value): type = .sourceNode; sourceID = source; name = value
            }
        }

        func exit() throws -> PersonalRule.Exit {
            switch (type, id, sourceID, name) {
            case (.defaultProxy, nil, nil, nil): .defaultProxy
            case (.configurationGroup, nil, let source?, let name?): .configurationGroup(source: source, name: name)
            case (.direct, nil, nil, nil): .direct
            case (.reject, nil, nil, nil): .reject
            case (.unassigned, nil, nil, nil): .unassigned
            case (.personal, let id?, nil, nil): .personal(id)
            case (.sourceNode, nil, let source?, let name?): .node(source: source, name: name)
            default: throw SourceIssue.stale
            }
        }
    }

    private struct Application: Codable {
        enum Kind: String, Codable { case bundle, processName, processPath, processNamePattern, processPathPattern }
        let type: Kind
        let value: String
        let bundleID: String?

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            type = try fields.decode(Kind.self, forKey: .type)
            value = try fields.decode(String.self, forKey: .value)
            bundleID = try fields.decodeIfPresent(String.self, forKey: .bundleID)
        }

        init(_ app: PersonalRule.Application, bundleID: String?) {
            value = app.value
            self.bundleID = bundleID
            switch app {
            case .bundle: type = .bundle
            case .name: type = .processName
            case .executable: type = .processPath
            case .namePattern: type = .processNamePattern
            case .pathPattern: type = .processPathPattern
            }
        }

        func append(to row: inout PersonalRule) throws {
            switch type {
            case .bundle:
                row.bundlePaths = (row.bundlePaths ?? []) + [value]
            case .processName, .processPath:
                guard value.hasPrefix("/") == (type == .processPath) else { throw SourceIssue.stale }
                row.processes.append(value)
            case .processNamePattern, .processPathPattern:
                guard value.hasPrefix("/") == (type == .processPathPattern) else { throw SourceIssue.stale }
                row.processPatterns = (row.processPatterns ?? []) + [value]
            }
            if let bundleID {
                if row.bundleIdentifiers == nil { row.bundleIdentifiers = [:] }
                row.bundleIdentifiers?[value] = bundleID
            }
        }
    }

    private struct Port: Codable {
        let from: Int
        let to: Int

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            from = try fields.decode(Int.self, forKey: .from)
            to = try fields.decode(Int.self, forKey: .to)
        }

        init(_ text: Substring) throws {
            let ends = text.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(ends.count), let a = Int(ends[0]), let b = Int(ends[ends.count - 1])
            else { throw SourceIssue.stale }
            from = a
            to = b
        }

        func text() throws -> String {
            guard from >= 0, from <= to, to <= 65535 else { throw SourceIssue.stale }
            return from == to ? String(from) : "\(from)-\(to)"
        }
    }

    private struct Destination: Codable {
        var serviceIDs: [String]?
        var addresses: [RoutingAddress]?
        var excludedAddresses: [RoutingAddress]?

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            serviceIDs = try fields.decodeIfPresent([String].self, forKey: .serviceIDs)
            addresses = try fields.decodeIfPresent([RoutingAddress].self, forKey: .addresses)
            excludedAddresses = try fields.decodeIfPresent([RoutingAddress].self, forKey: .excludedAddresses)
        }

        init(_ row: PersonalRule) throws {
            serviceIDs = row.serviceIDs
            if !row.addresses.isEmpty { addresses = try row.addresses.map(RoutingAddress.init) }
            excludedAddresses = try row.excludedAddresses?.map(RoutingAddress.init)
        }

        func apply(to row: inout PersonalRule) throws {
            var seen = Set<String>()
            let ids = (serviceIDs ?? []).filter { seen.insert($0).inserted }
            if !ids.isEmpty { row.serviceIDs = ids }
            row.addresses = addresses?.map(\.text) ?? []
            if let excludedAddresses, !excludedAddresses.isEmpty {
                guard !ids.isEmpty else { throw SourceIssue.stale }
                row.excludedAddresses = excludedAddresses.map(\.text)
            }
            guard !row.addresses.isEmpty || !ids.isEmpty else { throw SourceIssue.stale }
        }
    }

    private struct Match: Codable {
        enum Network: String, Codable { case any, tcp, udp }
        var applications: [Application]?
        var destination: Destination?
        var ports: [Port]?
        var network: Network?

        init(from decoder: Decoder) throws {
            let fields = try decoder.ruleFields(CodingKeys.self)
            applications = try fields.decodeIfPresent([Application].self, forKey: .applications)
            destination = try fields.decodeIfPresent(Destination.self, forKey: .destination)
            ports = try fields.decodeIfPresent([Port].self, forKey: .ports)
            network = try fields.decodeIfPresent(Network.self, forKey: .network)
        }

        init(_ row: PersonalRule) throws {
            if !row.applications.isEmpty {
                applications = row.applications.map { Application($0, bundleID: row.bundleIdentifiers?[$0.value]) }
            }
            if !row.addresses.isEmpty || row.hasServices { destination = try Destination(row) }
            if !row.ports.isEmpty { ports = try row.ports.split(separator: "/", omittingEmptySubsequences: false).map(Port.init) }
            switch row.transport {
            case .any: break
            case .tcp: network = .tcp
            case .udp: network = .udp
            }
        }

        func apply(to row: inout PersonalRule) throws {
            for app in applications ?? [] { try app.append(to: &row) }
            try destination?.apply(to: &row)
            row.ports = try (ports ?? []).map { try $0.text() }.joined(separator: "/")
            switch network {
            case .tcp: row.transport = .tcp
            case .udp: row.transport = .udp
            case .any, nil: row.transport = .any
            }
        }
    }
}
