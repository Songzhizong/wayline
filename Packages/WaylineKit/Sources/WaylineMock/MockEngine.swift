import WaylineDomain
import WaylineApplication

public struct MockEngine: ProxyEngine {
    public init() {}

    public static let sampleDelays = ["jp1": 48, "jp2": 53, "sg": 76, "hk": 24, "us": 152,
                                      "office": 8, "hk2": 38, "us2": 168, "uk": 201]

    public func latencyMilliseconds(for node: ProxyNode) async throws -> Int? {
        try Task.checkCancellation()
        if node.id.hasPrefix("personal:") {
            return node.id.utf8.reduce(0) { ($0 + Int($1)) % 170 } + 18
        }
        #if DEBUG
        if CommandLine.arguments.contains("-PreviewSubscriptionRegions"),
           let number = node.name.split(separator: " ").last.flatMap({ Int($0) }) {
            if number.isMultiple(of: 12) { return nil }
            return number % 12 == 1 ? 850 : 25 + number
        }
        #endif
        return Self.sampleDelays[node.id]
    }

    public static let nodes: [ProxyNode] = [
        .init(id: "jp1", name: "🇯🇵 日本 01", region: "东京", source: "示例订阅 A", transport: "Trojan"),
        .init(id: "jp2", name: "🇯🇵 日本 02", region: "东京", source: "示例订阅 A", transport: "VLESS"),
        .init(id: "sg", name: "🇸🇬 新加坡 01", region: "新加坡", source: "示例订阅 A", transport: "Trojan"),
        .init(id: "hk", name: "🇭🇰 香港 01", region: "香港", source: "示例订阅 A", transport: "Shadowsocks"),
        .init(id: "us", name: "🇺🇸 美国 01", region: "西雅图", source: "示例订阅 B", transport: "VLESS"),
        .init(id: "de", name: "🇩🇪 德国 01", region: "法兰克福", source: "示例订阅 B", transport: "Trojan"),
        .init(id: "hk2", name: "🇭🇰 香港 02", region: "香港", source: "示例订阅 A", transport: "VLESS"),
        .init(id: "us2", name: "🇺🇸 美国 02", region: "美国", source: "示例订阅 B", transport: "VLESS"),
        .init(id: "uk", name: "🇬🇧 英国 01", region: "英国", source: "示例订阅 B", transport: "Trojan"),
        .init(id: "fr", name: "🇫🇷 法国 01", region: "法国", source: "示例订阅 B", transport: "VLESS"),
        .init(id: "office", name: "Office", region: "本地", source: "手动添加", transport: "SOCKS5")
    ]
}

public actor MemoryFavorites: FavoriteRepository {
    private var ids: Set<String> = []
    public init() {}
    public func load() -> Set<String> { ids }
    public func save(_ ids: Set<String>) { self.ids = ids }
}
