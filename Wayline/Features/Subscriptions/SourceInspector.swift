import SwiftUI
import WaylineApplication
import WaylineDomain

extension SourceRow {
    func sourceLabel(local: Bool) -> String {
        if origin == .removed { return String(localized: "已移除") }
        if local { return String(localized: "本地配置") }
        return origin.custom ? String(localized: "附加", table: "Subscriptions") : String(localized: "原始", table: "Subscriptions")
    }

    var protocolName: String { NodeForm.protocolNames[type] ?? displayType(.nodes) }

}

struct SourceInspector: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let kind: ResourceKind
    let row: SourceRow
    let editable: Bool
    let open: (SourceAction) -> Void
    let close: () -> Void
    let manage: () -> Void

    var body: some View {
        WaylineCard(height: .fill) {
            WaylineCardHeader(String(localized: "\(kind.itemTitle)详情", table: "Subscriptions")) {
                Button("关闭", systemImage: "xmark", action: close)
                    .buttonStyle(.waylineIcon).keyboardShortcut(.cancelAction).help("关闭")
            }
            theme.listDivider
            WaylineScrollView(parentInset: theme.metrics.cardInset) {
                VStack(alignment: .leading, spacing: theme.metrics.large) {
                    Label { Text(verbatim: row.title) } icon: { kind.tab.sectionIcon }
                        .font(theme.fonts.section)
                        .lineLimit(3).truncationMode(.middle)
                    if !row.origin.custom && row.origin != .removed {
                        Label(String(localized: "原始资源 · 只读", table: "Subscriptions"), systemImage: "lock")
                            .foregroundStyle(theme.colors.muted).font(theme.fonts.compactBody)
                    }
                    fields
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }.frame(maxHeight: .infinity)
            theme.listDivider
            VStack(spacing: theme.metrics.small) {
                Button(row.origin.custom ? String(localized: "查看与编辑", table: "Subscriptions") : String(localized: "查看详情")) {
                    open(.record(kind, row, copy: false))
                }.disabled(row.yaml.isEmpty)
                if editable && row.origin != .removed {
                    if kind == .groups && !row.conflict && row.title == row.key(.groups) {
                        Button(String(localized: "管理成员", table: "Subscriptions"), action: manage)
                    }
                    Button(String(localized: "复制为新\(kind.itemTitle)", table: "Subscriptions")) {
                        open(.record(kind, row, copy: true))
                    }
                }
            }
            .buttonStyle(.waylineSecondary).controlSize(.regular).frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var fields: some View {
        WaylineInfoRow(String(localized: "来源"), value: row.sourceLabel(local: document.local))
        if kind == .nodes {
            WaylineInfoRow(String(localized: "协议"), value: row.protocolName)
            WaylineInfoRow(String(localized: "服务器", table: "Subscriptions"), value: document.displayServer(row))
            WaylineInfoRow(String(localized: "端口"), value: row.displayPort)
            let settings = NodeSettings(row.type)
            if settings.secure(row.values) {
                WaylineInfoRow("TLS", value: String(localized: "已启用"))
                if row.values["skip-cert-verify"] == "true" {
                    WaylineNotice(String(localized: "已跳过证书验证", table: "Subscriptions"))
                }
            }
            if settings.hasUDPOption && row.values["udp"] == "true" {
                WaylineInfoRow("UDP", value: String(localized: "已启用"))
            }
        } else {
            WaylineInfoRow(String(localized: "类型"), value: kind == .groups ? GroupSettings.labels[row.type] ?? row.displayType(kind) : row.displayType(kind))
        }
        if kind != .nodes, !row.detail.isEmpty { Text(row.detail).foregroundStyle(theme.colors.muted) }
        if kind == .groups, let members = row.values["proxies"] {
            theme.listDivider
            let names = GroupSettings.list(members)
            Text("共 \(names.count) 个成员", tableName: "Subscriptions").font(theme.fonts.label)
            LazyVStack(alignment: .leading, spacing: theme.metrics.small) {
                ForEach(names.indices, id: \.self) { i in
                    Text(verbatim: document.hidesName(names[i]) ? "••••" : names[i])
                }
            }
        }
        if let issue = row.groupIssue ?? row.ruleIssue ?? row.providerIssue ?? row.providerWarning {
            WaylineNotice(issue)
        }
    }
}
