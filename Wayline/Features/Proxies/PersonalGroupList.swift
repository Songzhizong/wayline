import SwiftUI
import WaylineApplication
import WaylineDomain

struct PersonalGroupList: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let route: GlobalRoute
    let present: (PersonalAction) -> Void
    let open: (String) -> Void
    let commands: (ProxyGroup) -> AnyView?

    var body: some View {
        let groups = model.personal.groups
        VStack(alignment: .leading, spacing: theme.metrics.large) {
            PersonalListHeader(page: .groups, count: groups.count, present: present)
            if groups.isEmpty {
                WaylineEmptyState(title: String(localized: "暂无策略组", table: "Proxies"),
                                  symbol: "square.3.layers.3d",
                                  detail: String(localized: "将服务器和代理链加入策略组，即可在个人规则中选择该组作为出口。", table: "Proxies"))
            } else {
                WaylineScrollView(parentInset: theme.metrics.large) {
                    LazyVStack(spacing: 0) {
                        ForEach(groups) { group in
                            row(group)
                                .waylineListRow(.detailed, separator: group.id != groups.last?.id)
                                .contextMenu { actions(group) }
                        }
                    }.waylineListContainer()
                }
            }
        }.padding(theme.metrics.large)
    }

    private func row(_ group: ProxyGroup) -> some View {
        HStack(spacing: theme.metrics.small) {
            Button { open(group.id) } label: {
                HStack(spacing: theme.metrics.medium) {
                    WaylineSectionIcon.groups
                    VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                        Text(verbatim: group.name).font(theme.fonts.label).truncationMode(.middle)
                        Text("\(group.mode.localizedTitle) · \(group.members.count) 个成员", tableName: "Nodes")
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if group.mode == .select {
                        VStack(alignment: .trailing, spacing: theme.metrics.titleGap) {
                            Text("当前选择", tableName: "Nodes").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                            if let member = route.selection.selected(group) {
                                MemberIdentity(member, personal: model.personal).label(in: group)
                            } else {
                                Text(verbatim: route.selection.selectionLabel(group)).foregroundStyle(theme.colors.warning)
                            }
                        }.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    Image(systemName: "chevron.right").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        .accessibilityHidden(true)
                }.lineLimit(1).frame(minHeight: theme.metrics.list.server)
            }.buttonStyle(.waylineRow).help(group.name).accessibilityHint("查看策略组")
            WaylineRowActions(name: group.name) { actions(group) }
        }.padding(.horizontal, theme.metrics.large)
    }

    @ViewBuilder private func actions(_ group: ProxyGroup) -> some View {
        Button("查看策略组") { open(group.id) }
        commands(group)
        Divider()
        let profile = route.selection.profile
        Button("设为全局出口") { model.chooseExit("group:" + group.id, for: profile, from: profile) }
            .disabled(!route.resolve("group:" + group.id).usable)
    }
}
