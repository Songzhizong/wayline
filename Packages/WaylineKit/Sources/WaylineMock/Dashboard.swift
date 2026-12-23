import Foundation
import WaylineDomain

extension MockEngine {
    private static let choices: [String: [Policy: String]] = [
        "日常方案": [.primary: "hk2", .developer: "us"],
        "工作方案": [.primary: "hk", .developer: "office"]
    ]

    private static func groups(_ defaults: [Policy: String]) -> [ProxyGroup] {
        let index = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, ProxyMember.node($0)) })
        func members(_ ids: [String]) -> [ProxyMember] { ids.compactMap { index[$0] } }
        let automatic = ProxyMember.group(id: "auto", name: "⚡ 自动选择")
        let publicNodes = members(["hk", "hk2", "jp1", "jp2", "sg", "us", "us2", "uk", "de", "fr"])
        let available = publicNodes + (defaults[.developer] == "office" ? members(["office"]) : [])
        return [
            .init(id: Policy.primary.rawValue, name: "🌐 节点选择",
                  members: [automatic] + available + [.direct], currentID: defaults[.primary]),
            .init(id: "auto", name: automatic.name, mode: .automatic, members: publicNodes, currentID: "hk"),
            .init(id: "media", name: "🎬 流媒体", members: members(["jp1", "jp2", "us", "sg"]) + [.direct], currentID: "jp1"),
            .init(id: Policy.developer.rawValue, name: "🤖 AI 服务", members: available, currentID: defaults[.developer]),
            .init(id: "game", name: "🎮 游戏", members: members(["jp2", "hk", "sg"]), currentID: "jp2"),
            .init(id: "ads", name: "🛡️ 广告拦截", members: [.reject, .direct], currentID: ProxyMember.reject.id)
        ]
    }

    public static let dashboard = DashboardData(
        routes: [
            .init(id: "com.apple.Safari", app: "Safari", host: "apple.com", policy: nil),
            .init(id: "com.microsoft.VSCode", app: "VS Code", host: "github.com", policy: .developer),
            .init(id: "com.google.Chrome", app: "Chrome", host: "example.org", policy: .primary)
        ],
        profiles: choices, address: "192.168.1.12", groups: choices.mapValues(groups),
        connections: 86
    ) { tick in
        let x = Double(tick)
        let down = 8 + 2.6 * cos(x * 0.33) + 1.7 * cos(x * 0.81) + 0.5 * cos(x * 1.8)
        return (down, 1.2 + 0.4 * cos(x * 0.48))
    }
}
