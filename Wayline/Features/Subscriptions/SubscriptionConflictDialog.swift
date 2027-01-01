import SwiftUI
import WaylineApplication
import WaylineDomain

extension LegacyResource {
    var displayName: String {
        if kind == .rules, row.origin != .removed { return String(localized: "规则 \(row.id + 1)", table: "Subscriptions") }
        return SourcePrivacy.sensitive(row.title) ? "••••" : row.title
    }

    var typeName: String {
        switch kind {
        case .nodes: row.protocolName
        case .groups: row.groupType
        case .proxyProviders, .ruleProviders: row.sourceType
        case .rules: row.displayType(.rules)
        }
    }
}

struct SubscriptionConflictDialog: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let store: SubscriptionStore
    let document: SourceDocument
    let resource: LegacyResource
    let label: String
    @ViewState private var name = ""
    @ViewState private var checked: Data?
    @ViewState private var affected = [LegacyResource]()
    @ViewState private var failure: String?
    @ViewState private var saving = false
    @ViewState private var inspect: LegacyResource?

    private var key: Data { Data(name.utf8) }
    private var valid: Bool { checked == key && failure == nil }
    private var original: LegacyResource? { resource.original(in: document) }

    var body: some View {
        FrostDialog(size: .large, title: String(localized: "处理覆写冲突", table: "Subscriptions"),
                    subtitle: label, symbol: "slider.horizontal.3", busy: saving, enabled: valid,
                    cancelTitle: String(localized: "返回", table: "Subscriptions"), cancel: { dismiss() },
                    primary: String(localized: "确认改名并同步", table: "Subscriptions"), submit: save) {
            WaylineNotice(String(localized: "名称冲突，合并已暂停。", table: "Subscriptions"))
            DialogSection(title: String(localized: "重命名附加资源", table: "Subscriptions")) {
                if let original {
                    definition(original, upstream: true)
                    DialogDivider()
                }
                definition(resource, upstream: false)
            }
            WaylineFormField(title: String(localized: "附加资源新名称", table: "Subscriptions")) {
                WaylineTextField(title: String(localized: "附加资源新名称", table: "Subscriptions"), text: $name,
                                 prompt: resource.displayName, autofocus: true)
                if let failure {
                    WaylineNotice(failure, kind: .error)
                } else if valid {
                    Label(String(localized: "名称可用，已通过合并校验。", table: "Subscriptions"),
                          systemImage: "checkmark.circle.fill").foregroundStyle(theme.colors.success)
                } else if !name.isEmpty {
                    WaylineLoadingState(String(localized: "正在校验并分析影响…", table: "Subscriptions"), style: .local)
                }
            }
            if valid {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("关联影响", tableName: "Subscriptions").font(theme.fonts.section)
                        WaylineCountBadge(affected.count, size: .compact)
                        Spacer()
                        Text("仅同步附加引用", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                    }
                    if !affected.isEmpty {
                        DialogSection {
                            ForEach(affected) { use in
                                if use.id != affected.first?.id { DialogDivider() }
                                HStack {
                                    Image(systemName: use.kind.symbol).foregroundStyle(use.kind.tint)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(use.displayName).font(theme.fonts.label)
                                        Text("引用将更新为「\(name)」", tableName: "Subscriptions")
                                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                                    }.lineLimit(2).truncationMode(.middle)
                                    Spacer()
                                    viewButton(use)
                                }
                            }
                        }
                    }
                }
            }
            WaylineNotice(String(localized: "保留两份资源，不修改原始订阅。保存前将重新校验，校验失败时保留原覆写。", table: "Subscriptions"), kind: .info)
        }
        .task(id: key) { await validate() }
        .sheet(item: $inspect) { entry in
            LegacyDefinition(resource: entry, document: document, label: label)
        }
    }

    private func definition(_ entry: LegacyResource, upstream: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: upstream ? "lock" : entry.kind.symbol)
                .foregroundStyle(upstream ? theme.colors.muted : entry.kind.tint).frame(width: 20)
            Text(upstream ? String(localized: "原始资源", table: "Subscriptions") :
                    String(localized: "附加资源", table: "Subscriptions")).frame(width: 82, alignment: .leading)
            Text(entry.displayName).font(theme.fonts.label).lineLimit(2).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.typeName).foregroundStyle(theme.colors.muted)
            viewButton(entry)
        }
    }

    private func viewButton(_ entry: LegacyResource) -> some View {
        Button(String(localized: "查看详情")) { inspect = entry }.buttonStyle(.waylineGhost).fixedSize()
    }

    private func validate() async {
        let candidate = name
        checked = nil
        failure = nil
        guard !candidate.isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(220))
            let rows = try await store.previewRename(resource, to: candidate, document: document)
            guard !Task.isCancelled else { return }
            affected = rows
            checked = Data(candidate.utf8)
        } catch {
            if !Task.isCancelled { failure = sourceMessage(error) }
        }
    }

    private func save() {
        guard valid, !saving else { return }
        let change = resource.rename(to: name)
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.save(change, document: document)
                dismiss()
            } catch { failure = sourceMessage(error) }
        }
    }
}

private struct LegacyDefinition: View {
    @Environment(\.dismiss) private var dismiss
    let resource: LegacyResource
    let document: SourceDocument
    let label: String
    @ViewState private var yaml = false
    @ViewState private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        FrostDialog(size: .large, title: resource.displayName, subtitle: label + " · " + resource.kind.itemTitle,
                    symbol: resource.kind.symbol, icon: resource.kind.headerIcon, tint: resource.kind.tint, cancelTitle: nil,
                    primary: String(localized: "完成"), submit: { dismiss() }) {
            DialogSection {
                WaylineInfoRow(String(localized: "类型"), value: resource.typeName)
                if resource.kind == .nodes {
                    WaylineInfoRow(String(localized: "服务器", table: "Subscriptions"),
                                   value: document.displayServer(resource.row) + " · " + resource.row.displayPort)
                } else if resource.kind == .groups {
                    WaylineInfoRow(String(localized: "成员构成", table: "Subscriptions"),
                                   value: GroupSettings.list(resource.row.values["proxies"]).count.formatted())
                } else if resource.kind.isProvider, resource.row.type == "inline" {
                    WaylineInfoRow(String(localized: "条目数", table: "Subscriptions"), value: resource.row.payloadCount.formatted())
                }
            }
            if !resource.row.yaml.isEmpty {
                WaylineDisclosure(title: "YAML", expanded: $yaml)
                if yaml {
                    SubscriptionYAML(text: resource.row.yaml, query: $query, focus: $searching)
                        .frame(height: 290)
                }
            }
        }
    }
}
