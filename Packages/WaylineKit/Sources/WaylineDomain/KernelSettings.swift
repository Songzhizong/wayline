import Foundation

public struct KernelSettings: Codable, Equatable, Sendable {
    public enum ProcessMode: String, Codable, Sendable { case strict, always, off }
    public enum Fingerprint: String, Codable, Sendable, CaseIterable {
        case automatic, chrome, safari, firefox, edge, ios, android, random
    }
    public var ipv6 = true
    public var tcpConcurrent = true
    public var unifiedDelay = true
    public var interfaceName = ""
    public var keepAlive = true
    public var keepAliveIdle = 600
    public var keepAliveInterval = 15
    public var fingerprint = Fingerprint.automatic
    public var processMode = ProcessMode.always
    public var sniffer = Sniffer()
    public var speedTest = SpeedTest()
    public var geo = Geography()
    public var automaticServices: Bool?
    public enum ServiceInterval: Int, Codable, Sendable, CaseIterable {
        case daily = 1, everyThreeDays = 3, weekly = 7, fortnightly = 14, everyThirtyDays = 30
    }
    public var serviceIntervalDays: ServiceInterval?

    // Catalog scheduling and batch concurrency do not change Mihomo’s configuration.
    public var runtimeSettings: Self {
        var copy = self
        copy.automaticServices = nil
        copy.serviceIntervalDays = nil
        copy.speedTest.concurrency = SpeedTest().concurrency
        return copy
    }

    public init() {}

    public struct Sniffer: Codable, Equatable, Sendable {
        public enum Mode: String, Codable, Sendable { case automatic, off, custom }
        public var mode = Mode.automatic
        public var http = true
        public var tls = true
        public var quic = true
        public var overrideDestination = false
        public var forceDomains: [String] = []
        public var skipDomains: [String] = []

        init() {}

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.mode) {
                mode = try values.decode(Mode.self, forKey: .mode)
            } else {
                // The old switch selected custom settings over the automatic profile.
                enum Legacy: String, CodingKey { case enabled }
                let old = try decoder.container(keyedBy: Legacy.self)
                if old.contains(.enabled) {
                    mode = try old.decode(Bool.self, forKey: .enabled) ? .custom : .automatic
                }
            }
            http = try values.decode(Bool.self, forKey: .http)
            tls = try values.decode(Bool.self, forKey: .tls)
            quic = try values.decode(Bool.self, forKey: .quic)
            overrideDestination = try values.decode(Bool.self, forKey: .overrideDestination)
            forceDomains = try values.decode([String].self, forKey: .forceDomains)
            skipDomains = try values.decode([String].self, forKey: .skipDomains)
        }
    }

    public struct SpeedTest: Codable, Equatable, Sendable {
        public enum Scope: String, Codable, Sendable { case profile, all, favorites }
        public static let defaultURL = "http://cp.cloudflare.com/generate_204"
        public var url = ""
        public var effectiveURL: String {
            let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
            return address.isEmpty ? Self.defaultURL : address
        }

        public var timeout = 5
        public static let concurrencyRange = 1...64
        public var concurrency = 32
        public var concurrencyLimit: Int {
            min(Self.concurrencyRange.upperBound, max(Self.concurrencyRange.lowerBound, concurrency))
        }
        package var concurrencyVersion: Int? = 3
        public var automatic = false
        public var intervalMinutes = 30
        public var onLaunch = false
        public var onNetworkChange = true
        public var scope = Scope.profile
        private var latencyVersion: Int? = 2
        public var fastMilliseconds = 300
        public var slowMilliseconds = 800

        public enum LatencyLevel: Sendable { case fast, medium, slow, unavailable }

        public func latencyLevel(milliseconds: Int) -> LatencyLevel {
            if milliseconds <= fastMilliseconds { return .fast }
            if milliseconds >= slowMilliseconds { return .slow }
            return .medium
        }
    }

    /// Display thresholds, scheduling and concurrency do not change an
    /// individual sample. Keep the cache across those preference changes.
    public func hasSameMeasurementSettings(as other: Self) -> Bool {
        speedTest.effectiveURL.utf8.elementsEqual(other.speedTest.effectiveURL.utf8) && speedTest.timeout == other.speedTest.timeout &&
        unifiedDelay == other.unifiedDelay && ipv6 == other.ipv6 &&
        tcpConcurrent == other.tcpConcurrent && interfaceName == other.interfaceName &&
        keepAlive == other.keepAlive && keepAliveIdle == other.keepAliveIdle &&
        keepAliveInterval == other.keepAliveInterval && fingerprint == other.fingerprint
    }

    public struct Geography: Codable, Equatable, Sendable {
        public var autoUpdate = true
        public var intervalHours = 168
        public var geoIP = ""
        public var geoSite = ""
        public var mmdb = ""
        public var asn = ""
    }

    /// These values are persisted even when their feature is off.
    public enum Timing: CaseIterable, Sendable {
        case idle, interval, testInterval

        public var field: SettingID {
            switch self {
            case .idle: .idle
            case .interval: .interval
            case .testInterval: .testInterval
            }
        }

        public var bounds: ClosedRange<Int> {
            switch self {
            case .idle: 1...3600
            case .interval: 1...600
            case .testInterval: 1...1440
            }
        }

        public var key: WritableKeyPath<KernelSettings, Int> {
            switch self {
            case .idle: \.keepAliveIdle
            case .interval: \.keepAliveInterval
            case .testInterval: \.speedTest.intervalMinutes
            }
        }

        public func enabled(in settings: KernelSettings) -> Bool {
            self == .testInterval ? settings.speedTest.automatic : settings.keepAlive
        }
    }

    public struct Issue: LocalizedError {
        let message: String
        public var errorDescription: String? { message }
        public enum Section: Sendable { case connection, sniffing, testing, geography }
        public let section: Section
        public let field: SettingID
        init(_ message: String, _ section: Section, _ field: SettingID) {
            self.field = field
            self.message = message
            self.section = section
        }
    }

    public func validated(force: String, skip: String, preserving saved: Self? = nil) throws -> Self {
        let result = checked(force: force, skip: skip, preserving: saved)
        if let issue = result.issues.first { throw issue }
        return result.value
    }

    // Only an unchanged, already-invalid field may survive a partial repair.
    func checked(force: String, skip: String, preserving saved: Self? = nil) -> (value: Self, issues: [Issue]) {
        var value = self
        var issues = [Issue]()
        func range(_ number: Int, _ old: Int?, _ bounds: ClosedRange<Int>, _ name: String,
                   _ section: Issue.Section, _ field: SettingID) {
            if number != old && !bounds.contains(number) {
                issues.append(Issue(String(localized: "\(name)应为 \(bounds.lowerBound) 至 \(bounds.upperBound)。", table: "Settings"), section, field))
            }
        }
        range(keepAliveIdle, saved?.keepAliveIdle, Timing.idle.bounds, String(localized: "保活空闲时间（秒）", table: "Settings"), .connection, .idle)
        range(keepAliveInterval, saved?.keepAliveInterval, Timing.interval.bounds, String(localized: "保活探测间隔（秒）"), .connection, .interval)
        if sniffer.mode == .custom && !sniffer.http && !sniffer.tls && !sniffer.quic,
           saved?.sniffer.mode != .custom || saved?.sniffer.http == true ||
            saved?.sniffer.tls == true || saved?.sniffer.quic == true {
            issues.append(Issue(String(localized: "开启嗅探时请至少选择一种协议。", table: "Settings"), .sniffing, .protocols))
        }
        func list(_ text: String, _ old: [String]?, _ name: String, _ field: SettingID) -> [String] {
            // Inactive lists are editable presets. Validate them when switching back to Custom.
            guard sniffer.mode == .custom else { return text.split(whereSeparator: \.isNewline).map(String.init) }
            do { return try Self.domains(text, name: name, field: field) }
            catch {
                if saved?.sniffer.mode == .custom, let old, old.joined(separator: "\n") == text { return old }
                issues.append(error)
                return []
            }
        }
        value.sniffer.forceDomains = list(force, saved?.sniffer.forceDomains, String(localized: "强制嗅探"), .force)
        value.sniffer.skipDomains = list(skip, saved?.sniffer.skipDomains, String(localized: "跳过嗅探"), .skip)
        if sniffer.mode == .custom, !Set(value.sniffer.forceDomains).isDisjoint(with: value.sniffer.skipDomains),
           saved?.sniffer.mode != .custom ||
           saved?.sniffer.forceDomains.joined(separator: "\n") != force ||
            saved?.sniffer.skipDomains.joined(separator: "\n") != skip {
            issues.append(Issue(String(localized: "同一域名不能同时强制和跳过嗅探。", table: "Settings"), .sniffing, .skip))
        }
        let test = speedTest
        let old = saved?.speedTest
        range(test.timeout, old?.timeout, 1...60, String(localized: "测速超时（秒）", table: "Settings"), .testing, .timeout)
        range(test.concurrency, old?.concurrency, SpeedTest.concurrencyRange, String(localized: "并发测速数量"), .testing, .concurrency)
        range(test.intervalMinutes, old?.intervalMinutes, Timing.testInterval.bounds, String(localized: "测速间隔（分钟）", table: "Settings"), .testing, .testInterval)
        range(test.fastMilliseconds, old?.fastMilliseconds, 1...9999, String(localized: "低延迟上限"), .testing, .fast)
        range(test.slowMilliseconds, old?.slowMilliseconds, 2...10000, String(localized: "高延迟下限"), .testing, .slow)
        if test.fastMilliseconds >= test.slowMilliseconds,
           old?.fastMilliseconds != test.fastMilliseconds || old?.slowMilliseconds != test.slowMilliseconds,
           !issues.contains(where: { $0.field == .fast || $0.field == .slow }) {
            issues.append(Issue(String(localized: "低延迟阈值必须小于高延迟阈值。", table: "Settings"), .testing, .slow))
        }
        func address(_ raw: String, _ old: String?, _ name: String, _ field: SettingID) -> String {
            do { return try Self.address(raw, name: name, field: field) }
            catch {
                if raw != old { issues.append(error) }
                return raw
            }
        }
        value.speedTest.url = address(test.url, old?.url, String(localized: "测速"), .url)
        range(geo.intervalHours, saved?.geo.intervalHours, 1...720, String(localized: "数据库更新间隔（小时）", table: "Settings"), .geography, .geoInterval)
        value.geo.geoIP = address(geo.geoIP, saved?.geo.geoIP, "GeoIP", .geoIP)
        value.geo.geoSite = address(geo.geoSite, saved?.geo.geoSite, "GeoSite", .geoSite)
        value.geo.mmdb = address(geo.mmdb, saved?.geo.mmdb, "MMDB", .mmdb)
        value.geo.asn = address(geo.asn, saved?.geo.asn, "ASN", .asn)
        return (value, issues)
    }

    package static func validTestAddress(_ address: String) -> Bool {
        (try? Self.address(address, name: "", field: .url)) == address
    }

    private static func address(_ raw: String, name: String, field: SettingID) throws(Issue) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        guard let url = URLComponents(string: text, encodingInvalidCharacters: false),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              (field == .url || url.query == nil), url.fragment == nil, (1...65535).contains(url.port ?? 443),
              let address = url.url,
              field != .url || (address.absoluteString.utf8.count <= 4096 && !host.contains("%"))
        else {
            if field == .url {
                throw Issue(String(localized: "测速地址须为不含凭据和片段的 HTTP(S) 网址。", table: "Settings"), .testing, field)
            }
            throw Issue(String(localized: "\(name)地址须为不含凭据、查询参数和片段的 HTTP(S) 网址。", table: "Settings"), .geography, field)
        }
        return text
    }

    private static func domains(_ text: String, name: String, field: SettingID) throws(Issue) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let entry = line.trimmingCharacters(in: .whitespaces).lowercased()
            if entry.isEmpty { continue }
            let host = entry.hasPrefix("*.") || entry.hasPrefix("+.") ? entry.dropFirst(2) : entry[...]
            guard !host.isEmpty, host.utf8.count <= 253,
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ part in
                      (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-"
                        && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                  }) else { throw Issue(String(localized: "\(name)第 \(index + 1) 行域名格式无效。", table: "Settings"), .sniffing, field) }
            if seen.insert(entry).inserted { result.append(entry) }
        }
        return result
    }

    public var redactedPreview: String {
        var copy = self
        copy.speedTest.url = "•••"
        copy.geo.geoIP = geo.geoIP.isEmpty ? "" : "•••"
        copy.geo.geoSite = geo.geoSite.isEmpty ? "" : "•••"
        copy.geo.mmdb = geo.mmdb.isEmpty ? "" : "•••"
        copy.geo.asn = geo.asn.isEmpty ? "" : "•••"
        copy.sniffer.forceDomains = sniffer.forceDomains.map { _ in "•••" }
        copy.sniffer.skipDomains = sniffer.skipDomains.map { _ in "•••" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(copy) else { return String(localized: "无法生成预览", table: "Settings") }
        return String(decoding: data, as: UTF8.self)
    }
}
