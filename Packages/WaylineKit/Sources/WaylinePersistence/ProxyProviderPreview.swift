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
        let large = CommandLine.arguments.contains("-PreviewSubscriptionRules")
        let regional = CommandLine.arguments.contains("-PreviewSubscriptionRegions")
        let flags = ["🇯🇵", "🇸🇬", "🇺🇸", "🇭🇰", "🇩🇪", "🇬🇧", "🇫🇷", "🇨🇦", "🇦🇺", "🇰🇷", "🇧🇷", "🇮🇹",
                     "🇳🇱", "🇳🇴", "🇩🇰", "🇦🇹", "🇮🇳", "🇲🇾", "🇨🇭", "🇵🇱", "🇪🇸", "🇮🇩", "🇹🇭", "🇸🇪"]
        let regions = flags.enumerated().flatMap { i, flag in
            Array(repeating: flag, count: i < 5 ? 30 - i * 5 : (i < 17 ? 3 : 2))
        }
        func name(_ index: Int) -> String {
            let prefix = regional ? regions[index - 1] + " " : ""
            return prefix + "示例节点 " + String(index)
        }
        func configuration(count: Int) -> Data {
            let nodes = (1...count).map { index in
                "  - {name: \(name(index)), type: http, server: n\(index).example.org, port: 8080}"
            }.joined(separator: "\n")
            let rules = large ? (1...10_000).map {
                "  - DOMAIN,r\($0).example.org,示例策略组"
            }.joined(separator: "\n") : "  - DOMAIN,login.example.org,DIRECT"
            let yaml = """
            proxies:
            \(nodes)
            proxy-groups:
              - {name: 示例策略组, type: select, proxies: [\(name(1)), \(name(2)), DIRECT]}
            """
            let routing = """
            rules:
            \(rules)
              - MATCH,示例策略组
            """
            if CommandLine.arguments.contains("-PreviewSubscriptionProviders") {
                let providers = """
                  - {name: 示例策略组 B, type: select, use: [示例集合 A]}
                proxy-providers:
                  示例集合 A:
                    type: inline
                    payload: [{name: 示例代理, type: http, server: proxy.example.org, port: 8080}]
                  示例集合 B:
                    type: inline
                    payload: [{name: 示例代理 B, type: http, server: b.example.org, port: 8080}]
                rule-providers:
                  示例规则集 A:
                    type: inline
                    behavior: domain
                    payload: [login.example.org]
                  示例规则集 B:
                    type: inline
                    behavior: ipcidr
                    payload: [192.0.2.0/24]
                """
                return Data([yaml, providers, routing].joined(separator: "\n").utf8)
            }
            return Data((yaml + "\n" + routing).utf8)
        }
        let data = configuration(count: regional ? regions.count : (large ? 50 : 32))
        let initial = regional ? configuration(count: regions.count - 8) : data
        var items = sources
        if regional {
            for i in items.indices {
                items[i].expiresAt = Calendar.current.date(byAdding: .day, value: [86, 32, 5][i % 3], to: .now)
            }
        }
        let samples = items
        let files = Self(data: secrets.root, subscriptions: secrets.root, secrets: secrets) { url in
            if url.host == "timeout.example.com" { throw URLError(.timedOut) }
            var payload = SubscriptionPayload(data: data)
            let source = samples.first { $0.host == url.host }
            payload.usage = source?.usage
            payload.expiry = source?.expiresAt
            return payload
        }
        for i in items.indices {
            let version = UUID()
            let item = items[i]
            try files.register(item.id, url: URL(string: "https://\(item.host)/demo")!)
            try files.writeCache(initial, for: item.id, version: version)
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
          重名示例: {type: file, path: sample.yaml, override: {proxy-name: [{pattern: '-[12]$', target: ''}]}}
          内联示例:
            type: inline
            payload:
              - {name: 示例一, type: socks5, server: example.invalid, port: 1080}
              - {name: 示例二, type: http, server: example.invalid, port: 8080}
        proxy-groups:
          - {name: 手动选择, type: select, use: [内联示例]}
          - {name: 示例空组, type: select, use: [内联示例], filter: '^none$'}
          - {name: 示例文件组, type: select, use: [本地文件]}
          - {name: 示例重名组, type: select, use: [重名示例], filter: '.*'}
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
        let folder = secrets.root.appending(path: item.id.uuidString + "/Providers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let nodes = "proxies: [{name: 示例节点-1, type: direct}, {name: 示例节点-2, type: direct}, {name: 示例三, type: direct}]"
        try Data(nodes.utf8).write(to: folder.appending(path: "sample.yaml"))
        try files.save([item])
        return files
    }
}
#endif
