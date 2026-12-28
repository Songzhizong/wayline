#if DEBUG
import Foundation
import Synchronization
import WaylineDomain

/// An explicitly requested sheet preview exercises the real repository
/// with disposable files, in-memory addresses and no network transport.
private final class PreviewSecrets: SubscriptionSecrets {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let entries = Mutex([UUID:Data]())
    func insert(_ data: Data, id: UUID) { entries.withLock { $0[id] = data } }
    func replace(_ data: Data, id: UUID) throws {
        try entries.withLock { entries in
            guard entries[id] != nil else { throw Subscription.Failure.credentials }
            entries[id] = data
        }
    }
    func read(_ id: UUID) throws -> Data {
        guard let data = entries.withLock({ $0[id] }) else { throw Subscription.Failure.credentials }
        return data
    }
    func delete(_ id: UUID) { entries.withLock { $0[id] = nil } }
    deinit { try? FileManager.default.removeItem(at: root) }
}

extension SubscriptionFiles {
    public static func libraryPreview(_ sources: [Subscription]) throws -> Self {
        let secrets = PreviewSecrets()
        let nodes = (1...32).map { index in
            "  - {name: 示例节点 \(index), type: http, server: n\(index).example.org, port: 8080}"
        }.joined(separator: "\n")
        let yaml = """
        proxies:
        \(nodes)
        proxy-groups:
          - {name: 示例策略组, type: select, proxies: [示例节点 1, 示例节点 2, DIRECT]}
        rules:
          - DOMAIN,login.example.org,DIRECT
          - MATCH,示例策略组
        """
        let data = Data(yaml.utf8)
        let files = Self(data: secrets.root, subscriptions: secrets.root, secrets: secrets) { url in
            if url.host == "timeout.example.com" { throw URLError(.timedOut) }
            var payload = SubscriptionPayload(data: data)
            payload.usage = sources.first { $0.host == url.host }?.usage
            return payload
        }
        var items = sources
        for i in items.indices {
            let version = UUID()
            let item = items[i]
            try files.register(item.id, url: URL(string: "https://\(item.host)/demo")!)
            try files.writeCache(data, for: item.id, version: version)
            items[i].cacheID = version
        }
        try files.save(items)
        return files
    }

    public static func providerPreview() throws -> Self {
        let secrets = PreviewSecrets()
        let files = Self(data: secrets.root, subscriptions: secrets.root, secrets: secrets) { _ in
            throw Subscription.Failure.network
        }
        var item = Subscription(localFile: secrets.root.appending(path: "集合示例.yaml"))
        let version = UUID()
        item.cacheID = version
        let yaml = """
        proxies: [{name: 本地入口, type: http, server: example.invalid, port: 80}]
        proxy-providers:
          远程示例: {type: http, url: https://example.invalid/feed, interval: 43200}
          本地文件: {type: file, path: providers/example.yaml}
          内联示例:
            type: inline
            payload:
              - {name: 示例一, type: socks5, server: example.invalid, port: 1080}
              - {name: 示例二, type: http, server: example.invalid, port: 8080}
        proxy-groups: [{name: 手动选择, type: select, use: [内联示例]}]
        rules: ['MATCH,手动选择']
        """
        secrets.insert(try JSONEncoder().encode(SourceAddress(url: nil)), id: item.id)
        let document = try SourceYAML.document(yaml, id: item.id, version: version)
        var links = ConfigurationLinks()
        for kind in ResourceKind.allCases where kind != .rules {
            for row in document[kind] { links.identities[kind.rawValue + ":" + row.key(kind)] = UUID() }
        }
        let content = try LocalContent(yaml: Data(yaml.utf8), links: links).encoded()
        try files.writeCache(content, for: item.id, version: version)
        try files.save([item])
        return files
    }
}
#endif
