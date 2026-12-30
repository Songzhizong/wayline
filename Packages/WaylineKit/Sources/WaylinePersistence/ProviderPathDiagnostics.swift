import Foundation
import WaylineDomain

/// Purely lexical checks. Never stat, open or resolve user-supplied paths.
struct ProviderPathDiagnostics {
    struct Finding {
        var error: String?
        var warning: String?
    }
    private struct Entry {
        let kind: ResourceKind
        let id: Int
        let path: String

        init?(_ kind: ResourceKind, _ row: SourceRow) {
            guard row.type == "file" else { return nil }
            self.kind = kind
            id = row.id
            let raw = row.values["path"] ?? ""
            if let key = RuleProviderSettings.normalizedPath(raw) { path = key }
            else if raw.hasPrefix("/") { path = raw }
            else { return nil }
        }
    }

    private var paths = [String:[Entry]]()
    init(_ doc: SourceDocument) {
        for kind in [ResourceKind.proxyProviders, .ruleProviders] {
            for row in doc[kind] {
                if let entry = Entry(kind, row) { paths[entry.path.lowercased(), default: []].append(entry) }
            }
        }
    }

    func check(_ kind: ResourceKind, _ row: SourceRow, excluding id: Int?, editing: Bool) -> Finding {
        if row.type != "file" { return Finding() }
        guard let entry = Entry(kind, row), !entry.path.trimmingCharacters(in: .whitespaces).isEmpty else {
            return Finding(error: String(localized: "请填写工作目录内的相对文件路径。", table: "Subscriptions"))
        }
        var warning: String?
        if entry.path.hasPrefix("/") {
            if editing { return Finding(error: String(localized: "请使用工作目录内的相对文件路径。", table: "Subscriptions")) }
            warning = String(localized: "绝对路径需要确认 Mihomo 的访问范围。", table: "Subscriptions")
        }
        for other in paths[entry.path.lowercased()] ?? [] where other.kind != kind || other.id != id {
            if entry.path != other.path { warning = String(localized: "路径仅大小写不同，可能指向同一文件。", table: "Subscriptions"); continue }
            warning = String(localized: "多个资源引用同一本地文件，请核对格式。", table: "Subscriptions")
        }
        return Finding(warning: warning)
    }
}
