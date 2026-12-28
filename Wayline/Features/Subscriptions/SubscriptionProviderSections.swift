import SwiftUI
import WaylineApplication
import WaylineDomain

extension SubscriptionResourceDialog {
    @ViewBuilder var providerSections: some View {
        let proxy = key.kind == .proxyProviders
        let inline = row.type == "inline"
        heading(proxy ? String(localized: "集合声明", table: "Subscriptions") : String(localized: "规则集定义", table: "Subscriptions"))
        WaylineCard {
            WaylineInfoRow(String(localized: "来源类型", table: "Subscriptions"), value: row.sourceType)
            if !inline {
                WaylineInfoRow(String(localized: "来源地址", table: "Subscriptions"), value: "••••••••")
            }
            if !proxy {
                WaylineInfoRow(String(localized: "行为类型", table: "Subscriptions"), value: row.behavior)
                if !inline { WaylineInfoRow(String(localized: "格式", table: "Subscriptions"), value: row.sourceFormat) }
            }
            if row.type == "http" { WaylineInfoRow(String(localized: "更新间隔"), value: row.sourceInterval) }
            if proxy {
                let check = row.values["health-check.enable"] == "true"
                let interval = Int(row.values["health-check.interval"] ?? "") ?? 0
                let period = check && interval > 0 ? " · " + Duration.seconds(interval).formatted(.units(width: .abbreviated)) : ""
                WaylineInfoRow(String(localized: "健康检查", table: "Subscriptions"), value: enabled(check) + period)
                if !inline {
                    WaylineInfoRow(String(localized: "外部节点数量", table: "Subscriptions"), value: String(localized: "未知"))
                }
            }
        }
        if !inline {
            Label(String(localized: "仅展示订阅声明，浏览时不会下载外部集合。", table: "Subscriptions"),
                  systemImage: "info.circle").foregroundStyle(theme.colors.muted)
        }
        outgoingProxies
        if proxy {
            if ["filter", "exclude-filter", "exclude-type"].contains(where: { row.values[$0] != nil }) {
                heading(String(localized: "筛选条件", table: "Subscriptions"))
                WaylineCard { filterFields }
            }
            if row.payloadCount > 0 {
                heading(inline ? String(localized: "内联节点", table: "Subscriptions") :
                            String(localized: "备用节点", table: "Subscriptions"), count: row.payloadCount)
                SubscriptionPayloadNodes(store: store, row: row, open: showEmbedded).id(key)
            } else if inline {
                WaylineEmptyState(title: String(localized: "暂无节点", table: "Subscriptions"), symbol: "server.rack")
            }
        } else if let value = row.values["payload"] {
            rulePayload(value, inline: inline)
        }
    }

    @ViewBuilder var filterFields: some View {
        if let include = row.values["filter"] {
            WaylineInfoRow(String(localized: "包含名称", table: "Subscriptions"), value: mask(include))
        }
        if let exclude = row.values["exclude-filter"] {
            WaylineInfoRow(String(localized: "排除名称", table: "Subscriptions"), value: mask(exclude))
        }
        if let types = row.values["exclude-type"] {
            WaylineInfoRow(String(localized: "排除协议", table: "Subscriptions"), value: mask(types))
        }
    }

    @ViewBuilder private func rulePayload(_ text: String, inline: Bool) -> some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let query = SubscriptionSearch(page.query)
        let indices = lines.indices.filter { query.words.isEmpty || query.matches(safeCondition(lines[$0])) }
        HStack {
            heading(inline ? String(localized: "内联规则", table: "Subscriptions") :
                        String(localized: "备用规则", table: "Subscriptions"), count: lines.count)
            Spacer()
            search(String(localized: "搜索规则类型或匹配内容", table: "Subscriptions"))
        }
        if indices.isEmpty {
            WaylineEmptyState(title: String(localized: "没有匹配项"), symbol: "magnifyingglass", reset: .init { page.query = "" })
        } else {
            LazyVStack(spacing: 0) {
                ForEach(indices, id: \.self) { i in
                    let raw = safeCondition(lines[i])
                    let classical = row.values["behavior"] == "classical"
                    let parts = raw.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
                    HStack {
                        Text(String(i + 1)).monospacedDigit().frame(width: 50, alignment: .leading)
                        if classical && parts.count == 2 {
                            Text(verbatim: String(parts[0])).frame(width: 150, alignment: .leading)
                            Text(verbatim: String(parts[1]))
                        } else { Text(verbatim: raw) }
                        Spacer()
                    }.textSelection(.enabled).padding(7)
                    theme.listDivider
                }
            }
        }
    }

    private func safeCondition(_ line: Substring) -> String {
        let text = String(line)
        return ParsedRule.isSensitive(text) ? "••••" : text
    }
}

private struct SubscriptionPayloadNodes: View {
    let store: SubscriptionStore
    let row: SourceRow
    let open: ([SourceRow], Int) -> Void
    @ViewState private var nodes = [SourceRow]()
    @ViewState private var error: String?

    var body: some View {
        LazyVStack {
            if let error { WaylineNotice(error, kind: .error) }
            else if nodes.isEmpty { ProgressView().controlSize(.small) }
            ForEach(nodes) { node in
                Button { open(nodes, node.id) } label: {
                    HStack {
                        Image(systemName: "server.rack")
                        Text(verbatim: node.title)
                        Spacer()
                        Text(node.protocolName).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                    }.padding(7).contentShape(Rectangle())
                }.buttonStyle(.waylineRow)
            }
        }
        .task {
            do {
                let definition = try store.draft(.proxyProviders, yaml: row.yaml)
                guard let payload = definition.values["payload"] else { throw SourceIssue.stale }
                nodes = try await store.payloadNodes(payload, validating: false)
            } catch { if !Task.isCancelled { self.error = sourceMessage(error) } }
        }
    }
}
