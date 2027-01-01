import SwiftUI
import WaylineDomain

struct MemberDetails: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let model: OverviewModel
    let member: ProxyMember
    let browse: (String) -> Void

    var body: some View {
        let identity = MemberIdentity(member, personal: model.personal)
        let icon = identity.region.map { AnyView(ServerRegionIcon(region: $0, size: theme.metrics.fieldHeight)) }
        FrostDialog(size: .small, title: member.node == nil ? member.name : identity.title, subtitle: String(localized: "成员详情", table: "Nodes"),
                    symbol: "network", icon: icon ?? AnyView(RoutingGlyph.network.image), primary: String(localized: "完成"), submit: { dismiss() }) {
            WaylineInfoRow(String(localized: "类型"), value: identity.kind)
            if let node = member.node {
                let invalid = model.personal.unresolved(node)
                let chain = model.personal.value.chains.first { PersonalLibrary.key($0.id) == node.id }
                let region = identity.region?.regionLabel ?? String(localized: "地区未知")
                WaylineInfoRow(String(localized: "地区"), value: chain != nil || node.region.isEmpty ? region : node.region)
                WaylineInfoRow(String(localized: "来源"), value: chain == nil || invalid ? node.source : String(localized: "我的代理"))
                if let chain {
                    if chain.mode != .fixed {
                        WaylineInfoRow(String(localized: "前置中转"), value: chain.mode.title)
                    }
                    ForEach(Array(chain.relays.enumerated()), id: \.element) { i, relay in
                        hop(chain.mode == .fixed ? String(localized: "前置中转") : String(i + 1), relay)
                    }
                    hop(String(localized: "最终出口"), chain.exit)
                }
                WaylineInfoRow(chain == nil ? String(localized: "延迟", table: "Nodes") : String(localized: "链路延迟", table: "Proxies")) {
                    if invalid {
                        WaylineStatusBadge(.init(String(localized: "引用失效"), .warning), style: .text)
                    } else {
                        MemberDelay(node: node, nodes: model.nodes, speed: model.settings.settings.kernel.speedTest,
                                    untested: String(localized: "未测速"))
                    }
                }
                Button(model.nodes.favorites.contains(node.id) ? String(localized: "取消节点收藏", table: "Nodes") : String(localized: "收藏节点")) {
                    Task { await model.nodes.toggle(node) }
                }.disabled(!model.nodes.ready).buttonStyle(.waylineSecondary).controlSize(.regular)
            }
            Divider()
            Text("所属策略组", tableName: "Nodes").font(theme.fonts.section)
            let groups = model.proxies.groups.filter { $0.members.contains(member) }
            if groups.isEmpty {
                Text("暂无所属策略组", tableName: "Nodes").foregroundStyle(theme.colors.muted)
            }
            ForEach(groups) { group in
                Button(group.name) { browse(group.id) }.buttonStyle(.waylineGhost).controlSize(.small)
            }
        }
    }

    private func hop(_ label: String, _ hop: PersonalLibrary.Hop) -> some View {
        WaylineInfoRow(label) {
            if let node = model.personal.catalog?.endpoint(hop),
               !model.personal.unresolved(node) {
                if hop.groupID != nil {
                    Label { Text(verbatim: node.name) } icon: { RoutingGlyph.group.icon(19) }.help(node.name + " · " + node.source)
                } else {
                    MemberLabel(node.name, region: model.personal.region(node), size: 19)
                        .help(node.name + " · " + node.source)
                }
            } else {
                WaylineStatusBadge(.init(String(localized: "引用失效"), .warning), style: .text)
            }
        }
    }
}
