import Foundation
import WaylineDomain

struct RuleProviderDiagnostics {
    private let paths: ProviderPathDiagnostics
    private var targets = Set(RuleChoices.builtins)

    private init(_ doc: SourceDocument) {
        for kind in [ResourceKind.groups, .nodes] {
            targets.formUnion(doc[kind].map { $0.key(kind) })
        }
        targets.subtract(doc.groupExclusions(index: nil))
        paths = ProviderPathDiagnostics(doc)
    }

    static func validate(_ row: SourceRow, replacing old: SourceRow?, in doc: SourceDocument) throws {
        let uses = (old.flatMap { doc.references[.ruleProviders]?[$0.id] } ?? []) + (doc.missingProviderUses[row.key(.ruleProviders)] ?? [])
        let result = try Self(doc).check(row, uses: uses, excluding: old?.id, editing: true)
        if let issue = result.error { throw SourceIssue.invalid(issue) }
    }

    static func inspect(_ doc: inout SourceDocument) throws {
        doc.notices.append(contentsOf: doc.providerErrors)
        let lookup = Self(doc)
        for row in doc[.ruleProviders] {
            try Task.checkCancellation()
            let uses = doc.references[.ruleProviders]?[row.id] ?? []
            doc.resources[.ruleProviders]?[row.id].providerUseCount = Set(uses.map(\.location)).count
            let result = try lookup.check(row, uses: uses, excluding: row.id, editing: false)
            guard let message = result.error ?? result.warning else { continue }
            if let error = result.error {
                doc.errors.insert(.provider(row.key(.ruleProviders), error))
                doc.providerErrors.append(error)
                doc.resources[.ruleProviders]?[row.id].providerIssue = error
            }
            if doc.providerNotices.count < 5 {
                doc.providerNotices[doc.notices.count] = row.id
                doc.notices.append(String(localized: "规则集 #\(row.id + 1) · \(message)", table: "Subscriptions"))
            }
        }
    }

    private struct Result {
        var error: String?
        var warning: String?
        static func invalid(_ text: String) -> Self { .init(error: text) }
    }

    private func check(_ row: SourceRow, uses: [SourceUse], excluding id: Int?, editing: Bool) throws -> Result {
        if let issue = row.providerIssue { return .invalid(issue) }
        let name = row.key(.ruleProviders), fields = row.values
        guard !name.isEmpty, !name.contains(","), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            return .invalid(String(localized: "名称不能为空或包含逗号、控制字符及首尾空格。", table: "Subscriptions"))
        }
        guard RuleProviderSettings.sources.contains(row.type),
              let behavior = fields["behavior"], RuleProviderSettings.behaviors.contains(behavior) else {
            return .invalid(String(localized: "请检查来源类型和匹配方式。", table: "Subscriptions"))
        }
        let format = fields["format"] ?? "yaml"
        guard ["yaml","text","mrs"].contains(format) else { return .invalid(String(localized: "文件格式无效。", table: "Subscriptions")) }
        var warning: String?
        if editing, let issue = RuleProviderSettings.incompatible(fields) { return .invalid(issue) }
        if row.type == "http" {
            guard let url = fields["url"], ProviderHTTP.validURL(url) else {
                return .invalid(String(localized: "请填写有效的 HTTP 或 HTTPS 下载地址。", table: "Subscriptions"))
            }
            if let proxy = fields["proxy"], !proxy.isEmpty, !targets.contains(proxy) {
                return .invalid(String(localized: "下载代理不存在或名称冲突。", table: "Subscriptions"))
            }
        }
        if row.type != "inline" {
            if behavior == "classical" && format == "mrs" { return .invalid(String(localized: "经典规则不能使用 MRS 文件。", table: "Subscriptions")) }
            let finding = paths.check(.ruleProviders, row, excluding: id, editing: editing)
            if let error = finding.error { return .invalid(error) }
            warning = finding.warning
            if let path = fields["path-in-bundle"], !path.isEmpty,
               RuleProviderSettings.normalizedPath(path) == nil || path.split(separator: "/").contains("..") {
                return .invalid(String(localized: "请填写 Bundle 内部相对路径。", table: "Subscriptions"))
            }
        }
        for use in uses {
            switch use.requirement {
            case .domain where behavior == "ipcidr", .ip where behavior == "domain":
                return .invalid(use.location + String(localized: " 与当前匹配方式不兼容。", table: "Subscriptions"))
            case .domain, .ip:
                if behavior == "classical" { warning = String(localized: "经典规则仅能使用引用位置提供的域名或 IP 信息。", table: "Subscriptions") }
            case .route where behavior != "ipcidr": warning = String(localized: "TUN 路由地址集合建议使用 IP 地址范围。", table: "Subscriptions")
            default: break
            }
        }
        let report = try RuleProviderSettings.Report.check(fields["payload"] ?? "", behavior: behavior)
        if let first = report.examples.first { return .invalid(String(localized: "第 \(first.line) 行 · \(first.message)", table: "Subscriptions")) }
        if report.count == 0 && row.type == "inline" {
            if editing { return .invalid(String(localized: "内联规则集至少需要一条内容。", table: "Subscriptions")) }
            warning = String(localized: "内联规则集为空。", table: "Subscriptions")
        }
        if report.duplicates > 0 { warning = String(localized: "规则内容有 \(report.duplicates) 条重复项。", table: "Subscriptions") }
        return Result(warning: warning)
    }
}
