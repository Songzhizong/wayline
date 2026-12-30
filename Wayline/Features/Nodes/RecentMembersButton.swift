import SwiftUI
import WaylineApplication
import WaylineDomain

struct RecentMembersButton: View {
    @Environment(\.wayline) private var theme
    @ViewState private var presented = false
    let model: OverviewModel
    let group: ProxyGroup
    let snapshot: ProxySelection

    private var title: String { String(localized: "最近使用", table: "Nodes") }

    var body: some View {
        Button { presented.toggle() } label: {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(presented ? theme.colors.accent : theme.colors.muted)
        }
        .buttonStyle(.waylineIcon).controlSize(.large)
        .accessibilityLabel(title)
        .background(presented ? theme.materials.accentWash : .clear,
                    in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
        .help(title)
        .popover(isPresented: $presented, arrowEdge: .top) {
            panel
        }
        .onChange(of: snapshot.selected(group)?.id) { presented = false }
    }

    private var panel: some View {
        let recent = snapshot.recentChoices(in: group.id)
        let selected = snapshot.selected(group)?.id
        return VStack(spacing: theme.metrics.small) {
            HStack {
                Text(title).font(theme.fonts.section)
                Spacer()
                Button(String(localized: "清空记录", table: "Nodes")) {
                    model.settings.updateState { snapshot.clearHistory(in: group.id, state: &$0) }
                }
                .buttonStyle(.waylineGhost).disabled(recent.isEmpty)
            }.padding(.leading, theme.metrics.small)
            Divider()
            if recent.isEmpty {
                Text("暂无使用记录", tableName: "Nodes")
                    .foregroundStyle(theme.colors.muted).frame(height: 64)
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    WaylineScrollView(parentInset: theme.metrics.medium) {
                        VStack(spacing: 0) {
                            ForEach(recent) { entry in
                                row(entry, current: selected != nil && group.member(id: entry.id)?.id == selected, now: context.date)
                            }
                        }
                    }
                }.frame(height: CGFloat(min(7, recent.count)) * theme.metrics.list.regular)
            }
        }
        .padding(theme.metrics.medium).frame(width: 368)
        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.ink)
    }

    private func row(_ entry: SessionState.RecentChoice, current: Bool, now: Date) -> some View {
        let member = group.member(id: entry.id)
        let time = now.timeIntervalSince(entry.selectedAt) < 60 ? String(localized: "刚刚", table: "Nodes")
            : entry.selectedAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        return Button {
            guard let member else { return }
            if current { presented = false }
            else { model.select(member, in: group, using: snapshot) }
        } label: {
            HStack(spacing: theme.metrics.small) {
                Image(systemName: "checkmark").foregroundStyle(theme.colors.accent)
                    .opacity(current ? 1 : 0).frame(width: 16).accessibilityHidden(true)
                if let member {
                    let identity = MemberIdentity(member, personal: model.personal)
                    let name = identity.title(in: group)
                    identity.icon(20).frame(width: 20)
                    Text(verbatim: name).fontWeight(.medium)
                        .truncationMode(.middle).help(name)
                    Spacer(minLength: 0)
                    if let node = member.node {
                        MemberDelay(node: node, nodes: model.nodes, speed: model.settings.settings.kernel.speedTest, inline: true)
                    }
                } else {
                    Image(systemName: "circle.dashed").frame(width: 20).accessibilityHidden(true)
                    Text(group.pendingProviders ? String(localized: "集合待加载", table: "Proxies")
                         : String(localized: "已移除的成员", table: "Nodes"))
                    Spacer(minLength: 0)
                    Text("—")
                }
                Text(current ? String(localized: "当前", table: "Nodes") : time)
                    .font(theme.fonts.caption).foregroundStyle(current ? theme.colors.accent : theme.colors.muted)
                    .frame(minWidth: 72, alignment: .trailing).fixedSize()
            }
            .lineLimit(1).padding(.horizontal, theme.metrics.small)
            .frame(height: theme.metrics.list.regular)
        }
        .buttonStyle(.waylineRow)
        .waylineListRow(selected: current, radius: theme.metrics.fieldRadius)
        .disabled(member == nil)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
