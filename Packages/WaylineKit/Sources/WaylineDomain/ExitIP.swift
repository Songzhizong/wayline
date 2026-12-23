import Foundation
import Network

public enum ExitSource: String, CaseIterable, Sendable {
    case locate = "IPLocate", query = "IPQuery", check = "ProxyCheck", fallback = "ipapi.is"
}

public enum ExitQuery: Sendable {
    case address
    case quality(ExitSource, String)

    public var url: URL? {
        switch self {
        case .address: return URL(string: "https://api.ip.sb/geoip")
        case let .quality(source, ip):
            guard ExitAddress.valid(ip) else { return nil }
            switch source {
            case .locate: return URL(string: "https://iplocate.io/api/lookup/\(ip)")
            case .query: return URL(string: "https://api.ipquery.io/\(ip)?format=json")
            case .check: return URL(string: "https://proxycheck.io/v3/\(ip)")
            case .fallback: return URL(string: "https://api.ipapi.is/?q=\(ip)")
            }
        }
    }
}

public struct ExitReply: Sendable {
    public let data: Data
    public let route: String?
    public init(_ data: Data, route: String? = nil) { self.data = data; self.route = route }
}

private typealias Object = [String: Any]
private extension Dictionary where Key == String, Value == Any {
    func sub(_ key: String) -> Object { self[key] as? Object ?? [:] }
    func flag(_ key: String) -> Bool? {
        guard let value = self[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    func text(_ key: String) -> String? {
        guard let s = self[key] as? String, !s.isEmpty, s.count <= 256,
              !s.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return s
    }
    var asNumber: String? {
        let raw = text("asn") ?? (self["asn"] as? NSNumber)?.stringValue ?? ""
        return UInt32(raw.uppercased().replacingOccurrences(of: "AS", with: "")).map { "AS\($0)" }
    }
}

public struct ExitAddress: Sendable {
    public let ip: String
    public let country, organization, asn, route: String?
    public static func valid(_ ip: String) -> Bool {
        ip.utf8.count <= 45 && ip.utf8.allSatisfy { isxdigit(Int32($0)) != 0 || $0 == 46 || $0 == 58 }
            && (IPv4Address(ip) != nil || IPv6Address(ip) != nil)
    }
    public init?(_ reply: ExitReply) {
        guard let obj = try? JSONSerialization.jsonObject(with: reply.data) as? Object,
              let value = obj.text("ip"), Self.valid(value) else { return nil }
        ip = value
        country = obj.text("country_code")?.uppercased().filterCode
        organization = obj.text("organization") ?? obj.text("asn_organization")
        asn = obj.asNumber
        route = reply.route
    }
}
private extension String {
    var filterCode: String? { utf8.count == 2 && utf8.allSatisfy { (65...90).contains($0) } ? self : nil }
}

public struct ExitReport: Sendable, Identifiable {
    public enum Kind: String, Sendable { case home = "住宅", mobile = "移动", business = "商业", hosting = "机房" }
    public let id: ExitSource
    public private(set) var kind: Kind?
    public private(set) var inferred = false
    public private(set) var organization, asn: String?
    public private(set) var vpn, proxy, tor, abuse: Bool?
    public var failed: Bool { kind == nil && vpn == nil && proxy == nil && tor == nil && abuse == nil }

    public init(_ source: ExitSource, ip: String, data: Data?) {
        id = source
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? Object,
              obj["error"] == nil, obj.text("ip").map({ $0 == ip }) ?? true else { return }
        var declared: String?
        switch source {
        case .locate, .fallback:
            let info = source == .locate ? obj.sub("privacy") : obj
            let company = obj.sub("company"), network = obj.sub("asn")
            declared = company.text("type") ?? network.text("type")
            if info.flag(source == .locate ? "is_hosting" : "is_datacenter") == true { kind = .hosting }
            else if info.flag("is_mobile") == true { kind = .mobile }
            organization = company.text("name") ?? network.text("name") ?? network.text("org")
            asn = network.asNumber
            vpn = info.flag("is_vpn"); proxy = info.flag("is_proxy")
            tor = info.flag("is_tor"); abuse = info.flag("is_abuser")
        case .query:
            let risk = obj.sub("risk"), network = obj.sub("isp")
            switch (risk.flag("is_datacenter"), risk.flag("is_mobile")) {
            case (true, _): kind = .hosting
            case (_, true): kind = .mobile
            case (false, false): kind = .home; inferred = true
            default: break
            }
            vpn = risk.flag("is_vpn"); proxy = risk.flag("is_proxy"); tor = risk.flag("is_tor")
            organization = network.text("org") ?? network.text("isp")
            asn = network.asNumber
        case .check:
            guard ["ok", "warning"].contains(obj.text("status")) else { return }
            let info = obj.sub(ip), network = info.sub("network"), flags = info.sub("detections")
            declared = network.text("type")
            if flags.flag("hosting") == true { kind = .hosting }
            organization = network.text("organisation")
            asn = network.asNumber
            vpn = flags.flag("vpn"); proxy = flags.flag("proxy"); tor = flags.flag("tor")
            let hits = [flags.flag("compromised"), flags.flag("scraper")].compactMap { $0 }
            abuse = hits.isEmpty ? nil : hits.contains(true)
        }
        if kind == nil {
            kind = switch declared?.lowercased() {
            case "isp", "residential": .home
            case "business": .business
            case "hosting": .hosting
            case "wireless", "mobile": .mobile
            default: nil
            }
        }
    }
}

public struct ExitQuality: Sendable {
    public let reports: [ExitReport]
    public let kind: ExitReport.Kind?
    public let score: Int?
    public let reasons: [String]
    public var grade: String? { score.map { $0 >= 80 ? String(localized: "优") : $0 >= 50 ? String(localized: "普通", table: "Overview") : String(localized: "风险", table: "Overview") } }

    public init(_ reports: [ExitReport]) {
        self.reports = reports
        let kinds = reports.compactMap(\.kind)
        let selected = kinds.contains(.hosting) ? ExitReport.Kind.hosting : kinds.contains(.mobile) ? .mobile :
            reports.first(where: { !$0.inferred && $0.kind != nil })?.kind ?? kinds.first
        kind = selected
        guard let selected, reports.contains(where: { $0.vpn != nil && $0.proxy != nil && $0.tor != nil }) else {
            score = nil; reasons = [String(localized: "数据不足，暂不评级", table: "Overview")]; return
        }
        var points = selected == .hosting ? 25 : selected == .business ? 10 : 0
        let kindTitle = NSLocalizedString(selected.rawValue, comment: "")
        var lines = points > 0 ? [String(localized: "\(kindTitle)网络，扣 \(points) 分", table: "Overview")] : []
        func deduct(_ label: String, _ values: [Bool?], _ weight: Int, weighted: Bool) {
            let answers = values.compactMap { $0 }
            let count = answers.filter { $0 }.count
            guard count > 0 else { return }
            let amount = weighted ? Int((Double(weight * count) / Double(answers.count)).rounded()) : weight
            points += amount
            lines.append(String(localized: "\(answers.count) 个来源中有 \(count) 个标记为\(label)，扣 \(amount) 分", table: "Overview"))
        }
        deduct("VPN", reports.map(\.vpn), 15, weighted: true)
        deduct(String(localized: "exitInspection.flag.proxy", defaultValue: "Proxy", table: "Overview"), reports.map(\.proxy), 20, weighted: true)
        deduct("Tor", reports.map(\.tor), 70, weighted: false)
        deduct(String(localized: "滥用"), reports.map(\.abuse), 55, weighted: false)
        score = max(0, 100 - points)
        reasons = lines.isEmpty ? [String(localized: "已返回的检测项均未命中风险", table: "Overview")] : lines
    }
}
