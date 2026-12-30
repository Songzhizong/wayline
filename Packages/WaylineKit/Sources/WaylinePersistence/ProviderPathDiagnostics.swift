import CryptoKit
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
        let automatic: Bool
        let writes: Bool
        let header: String?
        let age: String?

        init?(_ kind: ResourceKind, _ row: SourceRow) {
            // HTTP proxy responses use a per-source request digest, never the declared path.
            guard row.type != "inline", kind != .proxyProviders || row.type != "http" else { return nil }
            self.kind = kind
            id = row.id
            writes = row.type == "http"
            header = row.values["header"]
            age = row.values["ageDigest"]
            let raw = row.values["path"] ?? ""
            automatic = writes && raw.isEmpty
            if automatic {
                guard let url = row.values["url"] else { return nil }
                let hash = Insecure.MD5.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
                path = "rules/" + hash
            } else if let key = RuleProviderSettings.normalizedPath(raw) { path = key }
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
        if row.type == "inline" || (kind == .proxyProviders && row.type == "http") { return Finding() }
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
            if entry.automatic && other.automatic {
                if entry.header != other.header || entry.age != other.age {
                    let note = String(localized: "相同地址使用不同请求头或密钥，请指定独立缓存路径。", table: "Subscriptions")
                    if editing { return Finding(error: note) }
                    warning = note
                } else { warning = warning ?? String(localized: "相同下载地址会共用自动缓存路径，请核对请求头或设置独立路径。", table: "Subscriptions") }
            } else if entry.writes || other.writes {
                return Finding(error: String(localized: "缓存路径与其他代理集合或规则集冲突。", table: "Subscriptions"))
            } else { warning = String(localized: "多个资源引用同一本地文件，请核对格式。", table: "Subscriptions") }
        }
        return Finding(warning: warning)
    }
}
