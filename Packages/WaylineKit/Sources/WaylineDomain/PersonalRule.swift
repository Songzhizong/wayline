import Foundation
import Network

public struct PersonalRule: Identifiable, Equatable, Codable, Sendable {
    public enum Exit: Hashable, Codable, Sendable {
        case defaultProxy, configurationGroup(source: UUID, name: String)
        case direct, reject, unassigned, personal(UUID), node(source: UUID, name: String)
    }
    public enum Transport: String, Codable, CaseIterable, Sendable {
        case any = "任意", tcp = "TCP", udp = "UDP"
    }
    public private(set) var id: UUID
    public var name = ""
    public var enabled = true
    public var processes: [String] = []
    /// Absent in legacy archives. Never infer this scope from a path or bundle ID.
    public var bundlePaths: [String]?
    /// Only explicitly added patterns. Never reparse saved literal values.
    public var processPatterns: [String]?
    public var applications: [Application] {
        (bundlePaths ?? []).map(Application.bundle) + processes.map {
            $0.hasPrefix("/") ? .executable($0) : .name($0)
        } + (processPatterns ?? []).map {
            $0.hasPrefix("/") ? .pathPattern($0) : .namePattern($0)
        }
    }
    /// Used for icons and explicit rebinding only.
    public var bundleIdentifiers: [String:String]?
    public var addresses: [String] = []
    public var serviceIDs: [String]? {
        didSet { if oldValue != serviceIDs { serviceAddresses = nil } }
    }
    public var excludedAddresses: [String]?
    public var hasServices: Bool { serviceIDs?.isEmpty == false }
    // Derived from the effective catalog. Never encoded into the user document.
    public package(set) var serviceAddresses: [String]?
    public var missingServiceData: Bool { hasServices && serviceAddresses == nil }
    public mutating func removeService(_ id: String) {
        guard let ids = serviceIDs, ids.contains(id) else { return }
        let remaining = ids.filter { $0 != id }
        serviceIDs = remaining.isEmpty ? nil : remaining
        if remaining.isEmpty { excludedAddresses = nil }
    }

    public var ports = ""
    public var transport = Transport.any
    public var exit: Exit?
    // Expanded members carry their effective exit. Preserve explicit intent even
    // when it equals the group default. Legacy inline files always inherit.
    public var hasCustomExit = false
    public var followingMembers: [PersonalRule] { members.filter { !$0.hasCustomExit } }

    // nil is a standalone rule, [] is an empty group.
    package private(set) var groupedRules: [PersonalRule]?
    public var isGroup: Bool { groupedRules != nil }
    public var memberCount: Int { groupedRules?.count ?? 0 }

    /// Editing uses each member's own switch. Routing also accounts for the group switch.
    public var members: [PersonalRule] {
        get {
            (groupedRules ?? []).map { child in
                var row = child
                if !row.hasCustomExit { row.exit = exit }
                return row
            }
        }
        set {
            groupedRules = newValue.map { child in
                var row = child
                if !row.hasCustomExit { row.exit = nil }
                return row
            }
        }
    }

    // This conformance only reads and writes the pre-v3 inline representation.
    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, processes, bundlePaths, processPatterns, bundleIdentifiers
        case addresses, ports, transport, exit, groupedRules
    }

    public init(id: UUID = UUID()) { self.id = id }

    // Earlier versions let users repurpose the quick blocklist. Preserve their exact
    // conditions and outlet under a stable ordinary identity when reading old data.
    mutating func preserveCustomizedBlocklist() {
        if id == Self.blocklistID && !supportsQuickBlock {
            id = UUID(uuidString: "7F605B90-A15B-49D5-98E2-7D3173ABE08B")!
        }
    }

    public func copy() -> Self {
        var copy = PersonalRule()
        if isGroup { copy.members = members.map { $0.copy() } }
        copy.name = String(localized: "\(name) 副本")
        copy.bundlePaths = bundlePaths
        copy.processes = processes
        copy.processPatterns = processPatterns
        copy.bundleIdentifiers = bundleIdentifiers
        copy.addresses = addresses
        copy.serviceIDs = serviceIDs
        copy.excludedAddresses = excludedAddresses
        copy.serviceAddresses = serviceAddresses
        copy.ports = ports
        copy.transport = transport
        copy.exit = exit
        copy.hasCustomExit = hasCustomExit
        copy.enabled = enabled
        return copy
    }

    public static func values(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ";；\n\r"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    package static func validateAddress(_ item: String) throws {
        guard !item.contains("%") else { throw SourceIssue.invalid(String(localized: "IP 地址不能包含接口标识。", table: "Rules")) }
        if item.contains("/") {
            if let issue = MatchValidation.cidr(item) { throw SourceIssue.invalid(issue) }
            return
        }
        if IPv4Address(item) != nil || IPv6Address(item) != nil { return }
        let wildcard = item.hasPrefix("*.") || item.hasPrefix("+.")
        let host = wildcard ? String(item.dropFirst(2)) : item
        guard host.count <= 253, !host.allSatisfy({ $0.isNumber || $0 == "." }),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-" &&
                $0.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) }
              }) else { throw SourceIssue.invalid(String(localized: "请填写完整域名、*.example.org、+.example.org、IP 或 CIDR，不含协议和路径。", table: "Rules")) }
    }

    package func validateConditions() throws {
        let values = addresses + (excludedAddresses ?? []) + [ports]
        guard values.allSatisfy({
            $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !$0.contains { ",()\0".contains($0) || $0.isNewline }
        }) else { throw SourceIssue.invalid(String(localized: "匹配项或出口包含不支持的逗号、括号、换行或首尾空格。", table: "Rules")) }
        guard !applications.isEmpty || !addresses.isEmpty || hasServices || !ports.isEmpty || transport != .any else {
            throw SourceIssue.invalid(String(localized: "至少指定一个条件。其余连接将继续按原有规则分流。", table: "Rules"))
        }
        for app in applications { try app.validate() }
        for address in addresses + (excludedAddresses ?? []) { try Self.validateAddress(address) }
        guard (serviceIDs ?? []).allSatisfy(RoutingServices.validID),
              hasServices || excludedAddresses?.isEmpty != false else { throw SourceIssue.stale }
        if !ports.isEmpty, let issue = MatchValidation.ranges(ports, limit: 65535) {
            throw SourceIssue.invalid(issue)
        }
    }

    public var issue: String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !SourcePrivacy.sensitive(name), !name.contains(where: \.isNewline) else { return String(localized: "请填写不含敏感信息的规则名称。", table: "Rules") }
        guard let exit else { return String(localized: "请选择出口。", table: "Rules") }
        switch exit {
        case .configurationGroup(_, let name), .node(_, let name):
            if !GroupSettings.validName(name) || SourcePrivacy.sensitive(name) {
                return String(localized: "请重新选择配置节点。", table: "Rules")
            }
        default: break
        }
        if let groupedRules {
            guard id != Self.blocklistID, !hasServices, excludedAddresses == nil, applications.isEmpty, addresses.isEmpty, ports.isEmpty, transport == .any,
                  groupedRules.allSatisfy({ !$0.isGroup && $0.id != Self.blocklistID && $0.hasCustomExit == ($0.exit != nil) }) else {
                return String(localized: "规则组只能包含普通规则。", table: "Rules")
            }
            return members.lazy.compactMap(\.issue).first
        }
        if id == Self.blocklistID {
            guard supportsQuickBlock else { return String(localized: "拦截名单只能按目标地址拒绝连接。", table: "Rules") }
            if addresses.isEmpty { return nil }
        }
        do { try validateConditions() }
        catch SourceIssue.invalid(let message) { return message }
        catch { return String(localized: "请检查规则条件。", table: "Rules") }
        return nil
    }
}

extension PersonalRule {
    public enum Application: Equatable, Sendable {
        case bundle(String), executable(String), name(String), namePattern(String), pathPattern(String)

        public var value: String {
            switch self {
            case .bundle(let path), .executable(let path), .name(let path), .namePattern(let path), .pathPattern(let path): path
            }
        }

        private func validatePattern() throws {
            let path = value.hasPrefix("/")
            guard value.contains("*") || value.contains("?"),
                  value.unicodeScalars.contains(where: { !"/*?".unicodeScalars.contains($0) && !$0.properties.isWhitespace }),
                  !value.contains("**"), !value.hasSuffix("/"),
                  path || !value.contains("/") else {
                throw SourceIssue.invalid(String(localized: "通配条件需包含具体名称或路径。请用单个 * 匹配，不能使用 **。", table: "Rules"))
            }
            let parts = (path ? String(value.dropFirst()) : value).components(separatedBy: "/")
            guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw SourceIssue.invalid(String(localized: "通配路径需从 / 开始，不能包含空目录、. 或 ..。", table: "Rules"))
            }
        }

        func validate() throws {
            guard !value.isEmpty, !SourcePrivacy.sensitive(value),
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.contains(where: \.isNewline), !value.contains("\0") else {
                throw SourceIssue.invalid(String(localized: "请检查应用条件，移除敏感信息、换行或首尾空格。", table: "Rules"))
            }
            switch self {
            case .namePattern:
                guard !value.contains("/") else { throw SourceIssue.invalid(String(localized: "进程名中不能包含 /。", table: "Rules")) }
                try validatePattern()
            case .pathPattern:
                guard value.hasPrefix("/") else { throw SourceIssue.invalid(String(localized: "请填写以 / 开头的通配路径。", table: "Rules")) }
                try validatePattern()
            case .bundle(let path):
                let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                guard path.hasPrefix("/"), path.lowercased().hasSuffix(".app"),
                      components.last?.count ?? 0 > 4,
                      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                    throw SourceIssue.invalid(String(localized: "请选择有效的 .app 应用包。", table: "Rules"))
                }
            case .executable(let path):
                guard path.hasPrefix("/"), !path.hasSuffix("/") else { throw SourceIssue.invalid(String(localized: "请填写完整的可执行文件路径。", table: "Rules")) }
            case .name(let name):
                guard !name.contains("/") else { throw SourceIssue.invalid(String(localized: "请填写进程名或以 / 开头的完整路径。", table: "Rules")) }
            }
        }

        fileprivate func contains(_ other: Self) -> Bool {
            switch (self, other) {
            case (.bundle(let root), .bundle(let path)):
                return path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: (root + "/").utf8)
            case (.pathPattern(let a), .pathPattern(let b)), (.namePattern(let a), .namePattern(let b)):
                return a.utf8.elementsEqual(b.utf8)
            case (.name(let a), .name(let b)), (.executable(let a), .executable(let b)):
                return a.lowercased().utf8.elementsEqual(b.lowercased().utf8)
            default: return false
            }
        }

        fileprivate func overlaps(_ other: Self) -> Bool {
            switch (self, other) {
            case (.bundle(let root), .executable(let path)), (.executable(let path), .bundle(let root)):
                // Executable matching ignores case, so containment in a case-sensitive bundle is uncertain.
                return path.utf8.starts(with: (root + "/").utf8)
            default: return contains(other) || other.contains(self)
            }
        }
    }
}

/// A conservative warning. Unknown overlap (such as a process name versus a path) stays unclassified.
public enum RuleCoverage {
    public struct Warning: Sendable {
        public let earlier: UUID
        public let complete: Bool
    }
    private enum Address: Equatable {
        case domain(String)
        case network(Data, Int)

        init(_ text: String) {
            let parts = text.split(separator: "/", maxSplits: 1)
            let host = String(parts.first ?? "")
            let bits = parts.count == 2 ? Int(parts[1]) : nil
            if let bytes = IPv4Address(host)?.rawValue ?? IPv6Address(host)?.rawValue {
                self = .network(bytes, bits ?? bytes.count * 8)
            } else {
                self = .domain((text.hasSuffix(".") ? String(text.dropLast()) : text).lowercased())
            }
        }

        func intersection(_ other: Self) -> Self? {
            if contains(other) { return other }
            return other.contains(self) ? self : nil
        }

        func contains(_ other: Self) -> Bool {
            switch (self, other) {
            case let (.domain(pattern), .domain(name)):
                if pattern.hasPrefix("+.") {
                    return name == pattern.dropFirst(2) || name.hasSuffix(pattern.dropFirst())
                }
                if pattern.hasPrefix("*.") {
                    let root = name.hasPrefix("+.") ? String(name.dropFirst(2)) : name
                    return root.hasSuffix(pattern.dropFirst())
                }
                return pattern == name
            case let (.network(a, bits), .network(b, otherBits)):
                guard a.count == b.count, bits >= 0, bits <= otherBits, otherBits <= b.count * 8 else { return false }
                let bytes = bits / 8, remainder = bits % 8
                guard a.prefix(bytes) == b.prefix(bytes) else { return false }
                return remainder == 0 || (a[bytes] ^ b[bytes]) >> (8 - remainder) == 0
            default: return false
            }
        }
    }

    public static func subnet(_ text: String, containing ip: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MatchValidation.cidr(value) == nil, includes(ip, in: [value]),
              case .network(let address, let bits) = Address(value) else { return nil }
        let bytes = masked(address, bits)
        guard let base = IPv4Address(bytes)?.debugDescription ?? IPv6Address(bytes)?.debugDescription else { return nil }
        return base + "/" + String(bits)
    }

    private static func masked(_ address: Data, _ bits: Int) -> Data {
        var bytes = address
        for i in bytes.indices {
            bytes[i] &= UInt8.max << min(8, max(0, 8 * (i + 1) - bits))
        }
        return bytes
    }

    enum Addition { case covered, uncovered, restoresExcluded }

    static func addition(_ value: String, to rule: PersonalRule, known: [String]) -> Addition {
        let target = Address(value)
        let scope = Scope(rule)
        func custom(_ item: Address) -> Bool { scope.custom.contains { $0.contains(item) } }
        if custom(target) { return .covered }
        // A known domain and IP belong to one connection. Don't infer a DNS answer.
        let observed = known.map(Address.init)
        if observed.contains(where: target.contains), !scope.matches(known),
           observed.contains(where: { item in scope.services.contains { $0.contains(item) } }) {
            return .restoresExcluded
        }
        for excluded in scope.excluded {
            guard let hole = target.intersection(excluded), !custom(hole) else { continue }
            if scope.services.contains(where: { service in
                guard let affected = service.intersection(hole) else { return false }
                return !custom(affected)
            }) { return .restoresExcluded }
        }
        return scope.services.contains { $0.contains(target) } ? .covered : .uncovered
    }

    public static func includes(_ value: String, in addresses: [String]) -> Bool {
        let candidate = Address(value)
        return addresses.contains { Address($0).contains(candidate) }
    }

    static func includes(_ app: PersonalRule.Application, in applications: [PersonalRule.Application]) -> Bool {
        applications.contains { $0.contains(app) }
    }

    private struct Scope {
        let rule: PersonalRule
        let hosts: [Address]
        let custom: [Address]
        let services: [Address]
        let excluded: [Address]
        let apps: [PersonalRule.Application]
        let ports: [ClosedRange<Int>]
        init(_ rule: PersonalRule) {
            self.rule = rule
            custom = rule.addresses.map(Address.init)
            services = (rule.serviceAddresses ?? []).map(Address.init)
            excluded = (rule.excludedAddresses ?? []).map(Address.init)
            hosts = custom + services
            apps = rule.applications
            let ranges = rule.ports.split(separator: "/").compactMap { item -> ClosedRange<Int>? in
                let ends = item.split(separator: "-").compactMap { Int($0) }
                guard let a = ends.first, let b = ends.last, a >= 0, a <= b, b <= 65535 else { return nil }
                return a...b
            }.sorted { $0.lowerBound < $1.lowerBound }
            var merged = [ClosedRange<Int>]()
            for range in ranges {
                if let last = merged.last, range.lowerBound <= last.upperBound + 1 {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
                } else { merged.append(range) }
            }
            ports = merged
        }

        func matches(_ values: [String]) -> Bool {
            guard !rule.missingServiceData else { return false }
            if hosts.isEmpty { return true }
            let addresses = values.map(Address.init)
            func hit(_ items: [Address]) -> Bool {
                items.contains { item in addresses.contains(where: item.contains) }
            }
            return hit(custom) || (hit(services) && !hit(excluded))
        }

        private func overlapsHosts(_ other: Scope) -> Bool {
            hosts.isEmpty || other.hosts.isEmpty || other.hosts.contains { item in
                hosts.contains { $0.contains(item) || item.contains($0) }
            }
        }

        private func coversHosts(_ other: Scope) -> Bool {
            hosts.isEmpty || (!other.hosts.isEmpty && other.hosts.allSatisfy { item in
                hosts.contains { $0.contains(item) }
            })
        }
        func covers(_ other: Scope) -> Bool? {
            // Only report proven coverage. An exception can cut a hole in a larger prefix.
            guard !rule.missingServiceData, !other.rule.missingServiceData else { return nil }
            let identical = custom == other.custom && services == other.services && excluded == other.excluded
            if identical, custom.isEmpty, !services.isEmpty,
               services.allSatisfy({ item in excluded.contains { $0.contains(item) } }) { return nil }
            if !identical && (!excluded.isEmpty || !other.excluded.isEmpty) {
                guard other.hosts.count == 1, let host = other.hosts.first else { return nil }
                switch host {
                case .domain(let name) where !name.hasPrefix("*.") && !name.hasPrefix("+."):
                    guard matches([name]), other.matches([name]) else { return nil }
                case .network(let bytes, let bits) where bits == bytes.count * 8:
                    guard let text = (other.rule.addresses + (other.rule.serviceAddresses ?? [])).first,
                          matches([text]), other.matches([text]) else { return nil }
                default: return nil
                }
            }
            // An unknown target IP may later exclude a host, or be resolved only
            // by the later custom predicate. Neither proves full coverage.
            for item in other.hosts where !identical && services.contains(where: { $0.contains(item) }) &&
                !custom.contains(where: { $0.contains(item) }) {
                switch item {
                case .domain:
                    if excluded.contains(where: { if case .network = $0 { true } else { false } }) { return nil }
                case .network:
                    if other.custom.contains(where: { $0.contains(item) }) ||
                        excluded.contains(where: { if case .domain = $0 { true } else { false } }) { return nil }
                }
            }
            let network = rule.transport, next = other.rule.transport
            guard network == .any || next == .any || network == next,
                  identical || overlapsHosts(other),
                  apps.isEmpty || other.apps.isEmpty || other.apps.contains(where: { item in apps.contains { $0.overlaps(item) } }),
                  ports.isEmpty || other.ports.isEmpty || other.ports.contains(where: { p in ports.contains { $0.overlaps(p) } })
            else { return nil }
            return (network == .any || network == next)
                && (identical || coversHosts(other))
                && (apps.isEmpty || (!other.apps.isEmpty && other.apps.allSatisfy { item in apps.contains { $0.contains(item) } }))
                && (ports.isEmpty || ports == [0...65535] || (!other.ports.isEmpty && other.ports.allSatisfy { p in
                    ports.contains { $0.contains(p.lowerBound) && $0.contains(p.upperBound) }
                }))
        }
    }
    /// Check one proposed rule without losing an overlap to another warning on the same row.
    /// An outlet-only edit preserves precedence. Enabling a rule can also shadow later rules.
    public static func firstOverlap(for id: UUID, in rules: [PersonalRule], includingLater: Bool) -> PersonalRule? {
        let active = PersonalRuleSet.prioritizingBlocklist(rules).resolvedRules.filter(\.participatesInRouting)
        guard let index = active.firstIndex(where: { $0.id == id }) else { return nil }
        let target = Scope(active[index])
        if let earlier = active[..<index].first(where: { Scope($0).covers(target) != nil }) { return earlier }
        guard includingLater else { return nil }
        return active.dropFirst(index + 1).first { target.covers(Scope($0)) != nil }
    }

    /// For an editor draft only compare its own predecessors, retaining the
    /// same preference for full coverage as the complete list.
    public static func warnings(_ rules: [PersonalRule], only target: UUID? = nil) -> [UUID:Warning] {
        let scopes = PersonalRuleSet.prioritizingBlocklist(rules).resolvedRules.filter(\.participatesInRouting).map(Scope.init)
        var result = [UUID:Warning]()
        // Different single exact domains cannot overlap. Keep the other scopes
        // in a separate ordered list and merge by position to retain precedence.
        var exact = [String: [Int]]()
        var general = [Int]()
        for (i, current) in scopes.enumerated() {
            if Task.isCancelled { return [:] }
            func check(_ index: Int) -> Bool {
                let previous = scopes[index]
                guard let full = previous.covers(current) else { return false }
                if full || result[current.rule.id] == nil {
                    result[current.rule.id] = Warning(earlier: previous.rule.id, complete: full)
                }
                return full
            }
            if let target {
                guard current.rule.id == target else { continue }
                for index in 0..<i {
                    if Task.isCancelled { return [:] }
                    if check(index) { break }
                }
                break
            }
            if current.hosts.count == 1, case .domain(let name) = current.hosts[0], !name.hasPrefix("*."), !name.hasPrefix("+.") {
                let matches = exact[name] ?? []
                var a = 0, b = 0
                while a < matches.count || b < general.count {
                    if b == general.count || (a < matches.count && matches[a] < general[b]) {
                        if check(matches[a]) { break }
                        a += 1
                    } else {
                        if check(general[b]) { break }
                        b += 1
                    }
                }
                exact[name, default: []].append(i)
            } else {
                for index in 0..<i { if check(index) { break } }
                general.append(i)
            }
        }
        return result
    }
}

extension RuleCoverage {
    /// Match the known values of a simulated request using the same host and port parsing as coverage.
    public static func matches(_ rule: PersonalRule, process: Connection.Process, hosts: [String],
                               port: Int, transport: String) -> Bool {
        return matches(Scope(rule), process: process, hosts: hosts, port: port, transport: transport)
    }

    package static func accepts(_ rule: PersonalRule, processes: [Connection.Process]?, host: String, port: Int?) -> Bool {
        let scope = Scope(rule)
        if let port, !rule.ports.isEmpty && !scope.ports.contains(where: { $0.contains(port) }) { return false }
        if let processes, !processes.contains(where: { matches(scope.apps, process: $0) }) { return false }
        return host.isEmpty || scope.matches([host])
    }

    // Only concrete connection destinations are queried here. Keep the full Address
    // comparisons for rule-to-rule coverage, which also accepts patterns as input.
    private struct Destinations {
        var exact = Set<String>()
        var suffix = Set<String>()
        var networks = [Int: Set<Data>]()

        init(_ items: [Address]) {
            for item in items {
                switch item {
                case .domain(let name):
                    if name.hasPrefix("+.") || name.hasPrefix("*.") {
                        let root = String(name.dropFirst(2))
                        suffix.insert(root)
                        if name.hasPrefix("+.") { exact.insert(root) }
                    } else { exact.insert(name) }
                case .network(let bytes, let bits):
                    guard (0...bytes.count * 8).contains(bits) else { continue }
                    networks[bits, default: []].insert(masked(bytes, bits))
                }
            }
        }

        func contains(_ address: Address) -> Bool {
            switch address {
            case .domain(let name):
                if exact.contains(name) { return true }
                guard !suffix.isEmpty else { return false }
                var rest = name[...]
                while let dot = rest.firstIndex(of: ".") {
                    rest = rest[rest.index(after: dot)...]
                    if suffix.contains(String(rest)) { return true }
                }
                return false
            case .network(let bytes, let length):
                return networks.contains { bits, values in bits <= length && values.contains(masked(bytes, bits)) }
            }
        }
    }

    package enum Relevance { case unrelated, possible, related }

    /// Prepare once per observation. A later IP or incomplete process identity
    /// can suggest a connection, but cannot establish what the rule saw.
    package static func filter(_ rule: PersonalRule) -> (Connection) -> Relevance {
        let scope = Scope(rule)
        let custom = Destinations(scope.custom), services = Destinations(scope.services), excluded = Destinations(scope.excluded)
        return { row in
            guard accepts(scope, port: row.port, transport: row.transport), !rule.missingServiceData else { return .unrelated }
            let app = matches(scope.apps, process: row.process)
            if !app {
                guard !scope.hosts.isEmpty || !scope.ports.isEmpty,
                      scope.apps.contains(where: { condition in
                          switch condition {
                          case .bundle, .executable, .pathPattern: row.process.path == nil
                          case .name, .namePattern: row.process.name == nil
                          }
                      }) else { return .unrelated }
            }
            let relevance: Relevance = app ? .related : .possible
            if scope.hosts.isEmpty { return relevance }
            let host = (row.sniffHost ?? row.host).map(Address.init)
            if let host, custom.contains(host) { return relevance }
            let service = host.map(services.contains) == true
            let skip = host.map(excluded.contains) == true
            let withoutIP = service && !skip
            guard let ip = row.ip.map(Address.init) else { return withoutIP ? relevance : .unrelated }
            let withIP = custom.contains(ip) || ((service || services.contains(ip)) && !skip && !excluded.contains(ip))
            if case .domain = host, withIP != withoutIP { return .possible }
            return withIP ? relevance : .unrelated
        }
    }

    private static func matches(_ scope: Scope, process: Connection.Process, hosts: [String],
                                port: Int, transport: String) -> Bool {
        accepts(scope, port: port, transport: transport) && matches(scope.apps, process: process) && scope.matches(hosts)
    }

    private static func accepts(_ scope: Scope, port: Int, transport: String) -> Bool {
        let rule = scope.rule
        return rule.participatesInRouting && (rule.transport == .any || rule.transport.rawValue == transport)
            && (rule.ports.isEmpty || scope.ports.contains { $0.contains(port) })
    }

    private static func matches(_ apps: [PersonalRule.Application], process: Connection.Process) -> Bool {
        func glob(_ pattern: String, _ value: String?) -> Bool {
            guard let value else { return false }
            // Routing rules support only * and ?. Treat square brackets as literals.
            let escaped = pattern.replacingOccurrences(of: "[", with: "[[]")
            if pattern.hasPrefix("/") { return fnmatch(escaped, value, FNM_PATHNAME | FNM_NOESCAPE) == 0 }
            return fnmatch(escaped.lowercased(), value.lowercased(), FNM_NOESCAPE) == 0
        }
        return apps.isEmpty || apps.contains { app in
            switch app {
            case .bundle(let root): process.path?.hasPrefix(root + "/") == true
            case .name(let name): process.name?.caseInsensitiveCompare(name) == .orderedSame
            case .executable(let file): process.path?.caseInsensitiveCompare(file) == .orderedSame
            case .namePattern(let name): glob(name, process.name)
            case .pathPattern(let path): glob(path, process.path)
            }
        }
    }
}
