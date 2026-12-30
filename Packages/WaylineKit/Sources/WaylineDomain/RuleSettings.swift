import Foundation
import Network

/// Supported spelling and payload constraints for Mihomo 1.19.36.
public enum RuleSettings {
    public static let sections: [(String, [String])] = [
        (String(localized: "常用"), ["DOMAIN-SUFFIX", "PROCESS-NAME", "PROCESS-PATH", "IP-CIDR", "RULE-SET", "MATCH"]),
        (String(localized: "域名"), ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-WILDCARD", "DOMAIN-REGEX", "GEOSITE"]),
        (String(localized: "应用与进程"), ["PROCESS-NAME", "PROCESS-PATH", "PROCESS-NAME-WILDCARD", "PROCESS-PATH-WILDCARD",
                     "PROCESS-NAME-REGEX", "PROCESS-PATH-REGEX"]),
        (String(localized: "IP 地址"), ["IP-CIDR", "IP-SUFFIX", "GEOIP", "IP-ASN"]),
        (String(localized: "端口与网络"), ["DST-PORT", "SRC-PORT", "IN-PORT", "NETWORK"]),
        (String(localized: "入站"), ["IN-TYPE", "IN-NAME", "IN-USER"]),
        (String(localized: "规则集"), ["RULE-SET"]),
        (String(localized: "高级"), ["AND", "OR", "NOT", "SUB-RULE", "DSCP", "REMATCH-NAME"]),
        (String(localized: "兜底"), ["MATCH"])
    ]
    public static let labels = [
        "DOMAIN": String(localized: "完整域名"), "DOMAIN-SUFFIX": String(localized: "域名后缀"), "DOMAIN-KEYWORD": String(localized: "域名关键词", table: "Subscriptions"),
        "DOMAIN-WILDCARD": String(localized: "域名通配符", table: "Subscriptions"), "DOMAIN-REGEX": String(localized: "域名正则", table: "Subscriptions"), "GEOSITE": String(localized: "域名分类", table: "Subscriptions"),
        "IP-CIDR": String(localized: "IP 地址范围"), "IP-SUFFIX": String(localized: "IP 后缀", table: "Subscriptions"), "GEOIP": String(localized: "IP 地区", table: "Subscriptions"), "IP-ASN": String(localized: "自治系统号", table: "Subscriptions"),
        "DST-PORT": String(localized: "目标端口"), "SRC-PORT": String(localized: "来源端口", table: "Subscriptions"), "IN-PORT": String(localized: "入站端口", table: "Subscriptions"), "NETWORK": String(localized: "网络协议"),
        "IN-TYPE": String(localized: "入站类型", table: "Subscriptions"), "IN-NAME": String(localized: "入站名称", table: "Subscriptions"), "IN-USER": String(localized: "入站用户", table: "Subscriptions"), "DSCP": String(localized: "服务质量标记", table: "Subscriptions"),
        "REMATCH-NAME": String(localized: "重新匹配名称", table: "Subscriptions"), "PROCESS-NAME": String(localized: "进程名称"), "PROCESS-PATH": String(localized: "进程路径"),
        "PROCESS-NAME-WILDCARD": String(localized: "名称通配符", table: "Subscriptions"), "PROCESS-PATH-WILDCARD": String(localized: "路径通配符", table: "Subscriptions"),
        "PROCESS-NAME-REGEX": String(localized: "名称正则", table: "Subscriptions"), "PROCESS-PATH-REGEX": String(localized: "路径正则", table: "Subscriptions"), "RULE-SET": String(localized: "规则集"),
        "AND": String(localized: "全部满足", table: "Subscriptions"), "OR": String(localized: "任一满足", table: "Subscriptions"), "NOT": String(localized: "取反"), "SUB-RULE": String(localized: "调用子规则", table: "Subscriptions"), "MATCH": String(localized: "兜底规则")
    ]
    public static let logic: Set<String> = ["AND", "OR", "NOT", "SUB-RULE"]
    public static let ip: Set<String> = ["IP-CIDR", "IP-SUFFIX", "GEOIP", "IP-ASN"]
    public static let inbound = ["HTTP", "HTTPS", "SOCKS", "SOCKS4", "SOCKS5", "TUN", "REDIR", "TPROXY", "TUNNEL",
                                 "SHADOWSOCKS", "SNELL", "VMESS", "VLESS", "TROJAN", "TUIC", "HYSTERIA2", "ANYTLS",
                                 "MIERU", "SUDOKU", "TRUSTTUNNEL", "SHADOWQUIC", "INNER"]
    public static func base(_ type: String) -> String {
        if type == "IP-CIDR6" { return "IP-CIDR" }
        if type.hasPrefix("SRC-"), ip.contains(String(type.dropFirst(4))) { return String(type.dropFirst(4)) }
        return type
    }

    static func issue(_ type: String, _ value: String) -> String? {
        let base = base(type)
        switch base {
        case "FINAL": return String(localized: "此处不支持 FINAL，请使用 MATCH。", table: "Subscriptions")
        case "UID": return String(localized: "macOS 不支持 UID 规则。", table: "Subscriptions")
        case "MATCH": break
        case "IP-CIDR", "IP-SUFFIX":
            return MatchValidation.cidr(value)
        case "IP-ASN":
            guard let n = MatchValidation.decimal(value[...]), n <= UInt32.max else { return String(localized: "请输入数字形式的 ASN。", table: "Subscriptions") }
        case "DST-PORT", "SRC-PORT", "IN-PORT", "DSCP":
            let limit = type == "DSCP" ? 63 : 65535
            return MatchValidation.ranges(value, limit: limit, mihomo: true)
        case "NETWORK":
            if !["TCP", "UDP"].contains(value.uppercased()) { return String(localized: "网络协议仅支持 TCP 或 UDP。", table: "Subscriptions") }
        case "IN-NAME", "IN-USER", "IN-TYPE", "REMATCH-NAME":
            for item in value.split(separator: "/", omittingEmptySubsequences: false) {
                let option = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if option.isEmpty { return String(localized: "请用 / 分隔非空选项。", table: "Subscriptions") }
                if type == "IN-TYPE", !inbound.contains(option.uppercased()) { return String(localized: "无法识别入站类型。", table: "Subscriptions") }
            }
        case "PROCESS-PATH":
            if !value.hasPrefix("/") { return String(localized: "请填写可执行文件的完整路径。", table: "Subscriptions") }
        case "DOMAIN", "DOMAIN-SUFFIX":
            if value.contains(where: { $0.isWhitespace || "/:*?".contains($0) }) || value.contains("..") {
                return String(localized: "请填写域名，不含协议、路径或通配符。", table: "Subscriptions")
            }
        // ParsedRule already checked the spelling and parameter applicability.
        // Regex and wildcard syntax belongs to the native parser.
        default: break
        }
        return nil
    }
}

/// A snapshot of selectable local definitions. Ambiguous names are never offered for new references.
public struct RuleChoices: Sendable {
    public let groups, nodes, providers, subRules: [String]
    private let targets, sets, subs: Set<String>
    public static let builtins = GroupSettings.builtins + ["GLOBAL"]

    public init(_ doc: SourceDocument) {
        func names(_ kind: ResourceKind) -> [String] { doc[kind].map { $0.key(kind) } }
        func ambiguous(_ kinds: [ResourceKind]) -> Set<String> {
            var seen = Set<String>(), result = Set<String>()
            for kind in kinds {
                for row in doc[kind] + (doc.conflicts[kind] ?? []) {
                    let key = row.key(kind)
                    if row.conflict || !seen.insert(key).inserted { result.insert(key) }
                }
            }
            return result
        }
        let unavailable = ambiguous([.nodes, .groups])
        let missing = ambiguous([.ruleProviders])
        let validGroups = names(.groups).filter { !unavailable.contains($0) && !Self.builtins.contains($0) }
        let validNodes = names(.nodes).filter { !unavailable.contains($0) && !Self.builtins.contains($0) } + doc.links.ruleTargets.keys.sorted()
        let validProviders = names(.ruleProviders).filter { !missing.contains($0) } + doc.links.ruleSets.keys.sorted()
        groups = validGroups.filter { !doc.hiddenNames.contains($0) }
        nodes = validNodes.filter { !doc.hiddenNames.contains($0) }
        providers = validProviders.filter { !doc.hiddenNames.contains($0) }
        subRules = doc.subRuleNames.filter { !doc.hidesName($0) }
        targets = Set(validGroups + validNodes + Self.builtins).subtracting(unavailable)
        sets = Set(validProviders)
        subs = Set(doc.subRuleNames)
    }

    public func issue(_ rule: ParsedRule) -> String? {
        if let error = rule.issue { return error }
        for name in rule.providers where !sets.contains(name) { return String(localized: "规则集不存在或名称冲突。", table: "Subscriptions") }
        if rule.type == "SUB-RULE" { return subs.contains(rule.target) ? nil : String(localized: "子规则不存在。", table: "Subscriptions") }
        return targets.contains(rule.target) ? nil : String(localized: "目标策略不存在或名称冲突。", table: "Subscriptions")
    }
}
