import Foundation
import WaylineRuntimeAPI
import Network
import WaylineApplication
import WaylineDomain
import Yams

/// Source indices refer to the merged document for this compilation's revision.
enum RuleOrigin: Equatable, Sendable {
    case personal(UUID)
    case personalProtection(UUID)
    case tunPreference(SettingID, Int)
    case configuration(UUID, Int)
    case configurationProtection(UUID, Int)
    case subRule(UUID, String, Int)
    case fallback
    case fallbackProtection
}

enum MihomoRules {
    static func compile(_ input: RuntimeConfiguration, names: RuntimeNames, country: inout CountrySnapshot?,
                        loadCountry: () throws -> Data?) throws ->
        (fields: [String: Node], rules: [RuleOrigin], subrules: [String: [RuleOrigin]]) {
        let plan = input.configuration
        var rules = [Node]()
        var origins = [RuleOrigin]()
        var nested = [String: Node]()
        var nestedOrigins = [String: [RuleOrigin]]()
        func append(_ text: String, _ origin: RuleOrigin) {
            rules.append(YAML.string(text))
            origins.append(origin)
        }

        let processOff = input.settings.kernel.processMode == .off
        let personal = Dictionary(input.library.rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard personal.count == input.library.rules.count else {
            throw CompilationDiagnostic("duplicate_rule", String(localized: "个人规则身份重复。", table: "Runtime"))
        }
        for binding in plan.personal {
            guard var rule = personal[binding.id], rule.enabled, rule.issue == nil else {
                throw CompilationDiagnostic("stale_rule", String(localized: "个人规则已失效。", table: "Runtime"), resource: binding.id.uuidString)
            }
            guard !processOff || rule.applications.isEmpty else {
                throw CompilationDiagnostic("process_disabled", String(localized: "个人规则需要启用进程识别。", table: "Runtime"), resource: binding.id.uuidString)
            }
            let target = try names.resolve(binding.target)
            append(try rule.expression(target: target), .personal(rule.id))
            if !binding.target.hasPrefix("builtin:"), rule.transport != .tcp {
                // Use exactly the same predicates, narrowed to UDP. A skipped UDP adapter must
                // never expose this traffic to a later personal rule, LAN preference or MATCH.
                rule.transport = .udp
                append(try rule.expression(target: "REJECT"), .personalProtection(rule.id))
            }
        }
        if input.target == .capture(.tun) {
            try preferences(input.settings.bypass, append: append)
        }

        if let bound = plan.rules {
            guard let doc = input.documents[bound.source] else {
                throw CompilationDiagnostic("missing_rules", String(localized: "无法读取配置规则。", table: "Runtime"))
            }
            let rows = doc[.rules]
            let external = doc.enabled ? Set(doc.links.ruleTargets.values) : []
            // An imported subscription owns its normal fallback behavior. A user-authored
            // rule can also explicitly pin a proxy from its own source.
            func needsGuard(_ binding: ConfigurationRules.Binding, _ rule: ParsedRule, custom: Bool = false) -> Bool {
                !binding.target.hasPrefix("builtin:") && rule.type != "SUB-RULE" &&
                    (doc.local || custom || external.contains(binding.target)) && !tcpOnly(rule)
            }
            func countryLine(_ rule: ParsedRule, target: String) -> String {
                "GEOIP,CN," + target + (rule.parameters.isEmpty ? "" : ",no-resolve")
            }
            func rewrite(_ rule: ParsedRule, _ binding: ConfigurationRules.Binding, main: Bool = false) throws -> String {
                guard rule.issue == nil, rule.providerRanges.count == binding.sets.count else {
                    throw CompilationDiagnostic("invalid_rule", String(localized: "规则或引用已失效。", table: "Runtime"), index: binding.index)
                }
                guard !rule.requiresRematch, !["builtin:PASS", "builtin:PASS-RULE", "builtin:GLOBAL", "builtin:COMPATIBLE"].contains(binding.target) else {
                    throw CompilationDiagnostic("unsafe_rule", String(localized: "暂不支持重新匹配或可改变出口范围的内置策略。", table: "Runtime"), index: binding.index)
                }
                guard !rule.requiresProcess || !processOff else {
                    throw CompilationDiagnostic("process_disabled", String(localized: "配置规则需要启用进程识别。", table: "Runtime"), index: binding.index)
                }
                if rule.requiresGeodata {
                    guard main, rule.type == "GEOIP", rule.payload.uppercased() == "CN",
                          rule.parameters.isEmpty || rule.parameters == ["no-resolve"] else {
                        throw CompilationDiagnostic("geodata_unsupported", String(localized: "目前仅支持主规则中的 GEOIP,CN。", table: "Runtime"), index: binding.index)
                    }
                    if country == nil {
                        guard let bytes = try loadCountry() else {
                            throw CompilationDiagnostic("geodata_required", String(localized: "GeoIP 数据库不可用。请在「内核设置 → 地理数据库」中检查更新。", table: "Runtime"), index: binding.index)
                        }
                        country = CountrySnapshot(bytes)
                    }
                    return countryLine(rule, target: try names.resolve(binding.target))
                }
                return try rule.replacing(target: names.resolve(binding.target), providers: binding.sets.map(names.resolve))
            }
            for binding in bound.rows {
                let i = binding.index
                if i.isMultiple(of: 512) { try Task.checkCancellation() }
                guard rows.indices.contains(i) else { throw CompilationDiagnostic("stale_rule", String(localized: "配置规则已变更。", table: "Runtime"), index: i) }
                let rule = doc.parsedRules.count == rows.count ? doc.parsedRules[i] : ParsedRule(rows[i].yaml)
                let line = try rewrite(rule, binding, main: true)
                append(line, .configuration(doc.id, i))
                if needsGuard(binding, rule, custom: rows[i].origin.custom) {
                    // An adjacent identical predicate preserves regex commas, nesting and flags.
                    // With PASS and rematch disabled only a skipped adapter can reach it.
                    let reject = rule.requiresGeodata
                        ? countryLine(rule, target: "REJECT")
                        : try rule.replacing(target: "REJECT", providers: binding.sets.map(names.resolve))
                    append(reject, .configurationProtection(doc.id, i))
                }
            }
            for key in bound.subrules.keys.sorted() {
                let runtime = try names.resolve("sub:" + key)
                let parsed = doc.subRules[key] ?? []
                var entries = [Node]()
                var sources = [RuleOrigin]()
                for binding in bound.subrules[key] ?? [] {
                    guard parsed.indices.contains(binding.index) else {
                        throw CompilationDiagnostic("stale_subrule", String(localized: "子规则已变更。", table: "Runtime"), resource: runtime, index: binding.index)
                    }
                    let rule = parsed[binding.index]
                    // Sub-rules return an adapter to the main matcher before UDP support is
                    // checked. A guard inside the sub-rule cannot catch a skipped adapter.
                    guard !needsGuard(binding, rule) else {
                        throw CompilationDiagnostic("subrule_udp", String(localized: "无法保证该子规则指定的出口不会回退。", table: "Runtime"), resource: runtime, index: binding.index)
                    }
                    entries.append(YAML.string(try rewrite(rule, binding)))
                    sources.append(.subRule(doc.id, key, binding.index))
                }
                nested[runtime] = YAML.list(entries)
                nestedOrigins[runtime] = sources
            }
        }

        let fallback = try names.resolve(plan.fallback)
        let configured = plan.rules.flatMap { bound in bound.fallbackIndex.map { (bound.source, $0) } }
        let origin = configured.map { RuleOrigin.configuration($0.0, $0.1) } ?? .fallback
        if plan.fallback.hasPrefix("builtin:") {
            guard ["DIRECT", "REJECT", "REJECT-DROP"].contains(fallback) else {
                throw CompilationDiagnostic("unsafe_fallback", String(localized: "默认出口不能保证终止匹配。", table: "Runtime"))
            }
        } else {
            // A skipped final MATCH would otherwise become implicit DIRECT.
            let source = configured.map { RuleOrigin.configurationProtection($0.0, $0.1) } ?? .fallbackProtection
            append("NETWORK,UDP," + fallback, origin)
            append("NETWORK,UDP,REJECT", source)
        }
        append("MATCH," + fallback, origin)
        var fields = ["rules": YAML.list(rules)]
        if !nested.isEmpty { fields["sub-rules"] = YAML.map(nested) }
        return (fields, origins, nestedOrigins)
    }

    private static func tcpOnly(_ rule: ParsedRule) -> Bool {
        rule.type == "NETWORK" && rule.payload.uppercased() == "TCP"
    }

    private static func preferences(_ bypass: BypassSettings, append: (String, RuleOrigin) -> Void) throws {
        func direct(_ predicate: String, _ field: SettingID, _ index: Int) {
            append("AND,((IN-TYPE,TUN),(" + predicate + ")),DIRECT", .tunPreference(field, index))
        }
        if bypass.bypassLAN {
            let prefixes = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10"]
            for (i, prefix) in prefixes.enumerated() {
                direct("IP-CIDR," + prefix + ",no-resolve", .bypassLAN, i)
            }
        }
        if bypass.excludeSimpleHostnames {
            direct("DOMAIN-REGEX,^[^.:]+$", .simple, 0)
        }
        for (i, value) in bypass.bypassList.enumerated() {
            guard (try? BypassSettings.parse(value)) == [value] else {
                throw CompilationDiagnostic("invalid_bypass", String(localized: "绕过列表包含无效地址。", table: "Runtime"), index: i)
            }
            if value.contains("/") || IPv4Address(value) != nil || IPv6Address(value) != nil {
                let cidr = value.contains("/") ? value : value + (value.contains(":") ? "/128" : "/32")
                direct("IP-CIDR," + cidr + ",no-resolve", .bypass, i)
            } else {
                let domain = value.hasSuffix(".") ? String(value.dropLast()) : value
                direct((domain.hasPrefix("*.") ? "DOMAIN-WILDCARD," : "DOMAIN,") + domain, .bypass, i)
            }
        }
    }
}
