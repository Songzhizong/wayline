import SwiftUI
import WaylineApplication
import WaylineDomain

struct LegacyAssociations: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let document: SourceDocument
    let open: (LegacyAssociation) -> Void
    @ViewState private var rows = [LegacyAssociation]()
    @ViewState private var loaded: Key?

    private struct Key: Equatable {
        let version: UUID
        let revision: Int
        let generation: UUID
        let catalogs: [UUID]
        let library: UUID
        let ready: Bool
    }

    private var key: Key {
        Key(version: document.version, revision: document.revision, generation: model.generation,
            catalogs: model.configurations.map(\.snapshotID), library: model.personal.value.revision,
            ready: !model.personal.busy)
    }

    var body: some View {
        let current = key
        let count = rows.filter { !$0.valid }.count
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已有资源关联", tableName: "Subscriptions").font(theme.fonts.section)
                if loaded == current {
                    WaylineCountBadge(rows.count, size: .compact)
                    Spacer()
                    if count > 0 {
                        Label(String(localized: "\(count) 处待修复", table: "Subscriptions"),
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(theme.colors.warning)
                    }
                }
            }
            if loaded != current {
                WaylineLoadingState(String(localized: "正在读取配置…", table: "Subscriptions"), style: .local)
            } else if rows.isEmpty {
                Text("没有外部资源关联", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
            } else {
                DialogSection {
                    HStack {
                        Text("引用位置", tableName: "Subscriptions").frame(maxWidth: .infinity, alignment: .leading)
                        Text("关联资源", tableName: "Subscriptions").frame(maxWidth: .infinity, alignment: .leading)
                        Text("状态").frame(width: 92, alignment: .leading)
                        Text("操作", tableName: "Subscriptions").frame(width: 108, alignment: .trailing)
                    }.font(theme.fonts.label).foregroundStyle(theme.colors.muted)
                    LazyVStack(spacing: 6) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            DialogDivider()
                            association(row)
                        }
                    }
                }
            }
        }
        .task(id: current) {
            let result = await LegacyAssociation.list(document, sources: model.configurations, personal: model.personal.catalog)
            guard !Task.isCancelled else { return }
            rows = result
            loaded = current
        }
    }

    private func association(_ value: LegacyAssociation) -> some View {
        let title = value.owner?.displayName ?? (value.missingGroup == nil ?
            String(localized: "默认节点来源", table: "Subscriptions") : value.name ?? "—")
        let kind = value.owner?.kind ?? .groups
        return HStack(spacing: 8) {
            HStack {
                Image(systemName: kind.symbol).foregroundStyle(theme.colors.muted)
                cell(title, role(value.role))
            }.frame(maxWidth: .infinity, alignment: .leading)
            cell(value.missingGroup == nil ? value.name ?? String(localized: "不可用") : "—", value.source)
                .frame(maxWidth: .infinity, alignment: .leading)
            Label(value.valid ? String(localized: "正常") : String(localized: "已失效", table: "Subscriptions"),
                  systemImage: value.valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(value.valid ? theme.colors.success : theme.colors.warning)
                .font(theme.fonts.compactBody).frame(width: 92, alignment: .leading)
            Button(value.valid ? String(localized: "查看详情") : String(localized: "修复关联…", table: "Subscriptions")) {
                open(value)
            }.buttonStyle(.waylineGhost).frame(width: 108, alignment: .trailing)
        }
    }

    private func cell(_ title: String, _ subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(theme.fonts.label).help(title)
            if let subtitle { Text(subtitle).foregroundStyle(theme.colors.muted).font(theme.fonts.caption).help(subtitle) }
        }.lineLimit(2).truncationMode(.middle)
    }

    private func role(_ role: LegacyAssociation.Role) -> String {
        switch role {
        case .member: String(localized: "固定成员", table: "Subscriptions")
        case .nodes: String(localized: "节点来源", table: "Proxies")
        case .provider: ResourceKind.proxyProviders.itemTitle
        case .exit: String(localized: "目标出口", table: "Subscriptions")
        case .ruleSet: String(localized: "匹配规则集", table: "Subscriptions")
        case .missingGroup: String(localized: "策略组已移除", table: "Subscriptions")
        case .groupType: String(localized: "策略组类型已变更", table: "Subscriptions")
        }
    }
}
