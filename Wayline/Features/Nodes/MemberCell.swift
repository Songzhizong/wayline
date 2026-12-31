import SwiftUI
import WaylineDomain

struct MemberColumns<Delay: View>: View {
    @Environment(\.wayline) private var theme
    var identity: MemberIdentity?
    var selected = false
    var added = false
    let test: MemberServiceTest?
    let speed: KernelSettings.SpeedTest
    let wide: Bool
    @ViewBuilder var delay: () -> Delay

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.colors.accent)
                .opacity(selected ? 1 : 0).accessibilityHidden(true)
            HStack(spacing: 7) {
                identity?.icon(21)
                Text(verbatim: identity?.title ?? String(localized: "成员", table: "Nodes")).truncationMode(.middle)
                    .font(identity == nil ? theme.fonts.compactBody.weight(.medium) : theme.fonts.label)
                if added {
                    WaylineTag(String(localized: "手动添加"), inline: true).fixedSize()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(identity?.kind ?? String(localized: "类型")).waylineColumn(.init(86))
            Text(identity == nil ? String(localized: "来源") : identity?.member.kind == "代理链" ? String(localized: "我的代理") : identity?.member.node?.source ?? "—")
                .waylineColumn(.init(94))
            if let test {
                if wide { delay().waylineNumberColumn(88) }
                response(test)
            } else { delay().waylineNumberColumn(88) }
        }
        .lineLimit(1).padding(.horizontal, 9).frame(minHeight: theme.metrics.list.regular).contentShape(Rectangle())
        .foregroundStyle(identity == nil ? theme.colors.muted : theme.colors.ink)
    }

    private func response(_ test: MemberServiceTest) -> some View {
        Group {
            if let identity {
                if identity.member.node != nil { MemberResponse(test: test, id: identity.member.id, speed: speed) }
                else { Color.clear.frame(height: 1) }
            } else {
                Text(verbatim: test.run.target.name).help(test.run.target.name)
            }
        }.waylineNumberColumn(100)
    }
}

struct MemberCell<Actions: View>: View {
    @ViewState private var hovered = false
    @Environment(\.wayline) private var theme
    let identity: MemberIdentity
    let added: Bool
    let showSource: Bool
    let list: Bool
    let index: Int
    let selected: Bool
    let manual: Bool
    let nodes: NodesViewModel
    let speed: KernelSettings.SpeedTest
    let test: MemberServiceTest?
    let wide: Bool
    let choose: () -> Void
    let inspect: () -> Void
    let browse: (String) -> Void
    @ViewBuilder let actions: () -> Actions
    private var member: ProxyMember { identity.member }

    private var metadata: some View {
        let source = showSource ? member.node?.source : nil
        let kind = [source, identity.kind].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 4) {
            if identity.member.kind == "代理链" {
                Image(systemName: "link").accessibilityHidden(true)
            }
            if added {
                ViewThatFits(in: .horizontal) {
                    WaylineTag(kind + String(localized: " · 手动添加", table: "Nodes"), size: .regular, inline: true).fixedSize()
                    WaylineTag(kind + String(localized: " · 手动添加", table: "Nodes"), inline: true).fixedSize()
                    WaylineTag(String(localized: "手动添加"), inline: true)
                }
            } else {
                WaylineTag(kind, size: .regular, inline: true).truncationMode(.middle)
            }
        }
    }

    private var card: some View {
        HStack(spacing: 8) {
            identity.icon(22).foregroundStyle(theme.colors.accent)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(verbatim: identity.title).font(theme.fonts.label).truncationMode(.middle)
                    Spacer(minLength: hovered ? 24 : 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(theme.fonts.rowIcon)
                            .foregroundStyle(theme.colors.accent).accessibilityHidden(true)
                    }
                }
                HStack(spacing: 4) {
                    metadata
                    Spacer(minLength: 0)
                    if let node = member.node {
                        if let test {
                            MemberResponse(test: test, id: member.id, speed: speed)
                        } else {
                            MemberDelay(node: node, nodes: nodes, speed: speed, inline: true)
                        }
                    }
                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).frame(height: 23)
            }
        }
        .lineLimit(1).padding(.horizontal, 10).frame(height: 66).contentShape(Rectangle())
    }

    var body: some View {
        // Keep one grid item regardless of the presentation and selection state.
        ZStack {
            if list {
                memberControl.waylineListRow(radius: WaylineRowSelection.radius, interactive: !selected)
                    .background(WaylineRowFill(index: index, selected: selected))
                    .overlay(WaylineRowMenu(accent: theme.colors.accent) { WaylineRowMenu.hosting(actions()) })
            } else {
                memberControl.waylineCardSurface(.compact, selected: selected)
                    .overlay(alignment: .topTrailing) {
                        if hovered {
                            Menu(content: actions) {
                                Image(systemName: "ellipsis")
                            }
                            .menuStyle(.button).menuIndicator(.hidden)
                            .buttonStyle(.waylineIcon).controlSize(.small)
                            .accessibilityLabel("更多操作").help("更多操作")
                            .padding(.top, 6).padding(.trailing, selected ? 34 : 6)
                        }
                    }
                    .onHover { hovered = $0 }
            }
        }
        .contextMenu(menuItems: actions)
    }

    private var memberControl: some View {
        ZStack(alignment: list ? .trailing : .bottomTrailing) {
            Button(action: manual ? choose : inspect) {
                if list {
                    MemberColumns(identity: identity, selected: selected, added: added, test: test, speed: speed, wide: wide) {
                        if let node = member.node { MemberDelay(node: node, nodes: nodes, speed: speed) }
                        else if member == .direct || member == .reject { Text("—") }
                    }
                } else {
                    card
                }
            }.buttonStyle(.waylineRow).accessibilityAddTraits(selected ? .isSelected : [])
                .help([member.name, member.node?.source].compactMap { $0 }.joined(separator: " · "))
            if case .group(let child, _) = member {
                Button { browse(child) } label: {
                    Image(systemName: "chevron.right").frame(width: 30, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("查看策略组")
                    .padding(.trailing, 6).padding(.bottom, list ? 0 : 5).help("查看策略组")
            }
        }
    }
}
