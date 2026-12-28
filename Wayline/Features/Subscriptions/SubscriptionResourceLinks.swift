import SwiftUI
import WaylineApplication
import WaylineDomain

extension SubscriptionResourceDialog {
    @ViewBuilder var nodeSections: some View {
        if let node {
            let summary = model.nodes.subscriptionSummary(for: [node], speed: model.settings.settings.kernel.speedTest)
            WaylineCard {
                HStack {
                    SubscriptionLatency(node: node)
                    if let date = summary.latest {
                        if summary.normal == 1 { Text("正常").foregroundStyle(theme.colors.success) }
                        if summary.slow == 1 { Text("高延迟", tableName: "Subscriptions").foregroundStyle(theme.colors.warning) }
                        Text(subscriptionTime(date)).foregroundStyle(theme.colors.muted)
                    }
                    Spacer()
                    Button(String(localized: "重新检测", table: "Subscriptions"), systemImage: "waveform.path.ecg") {
                        model.checkSubscriptionNodes([node]) { notify($0, .error) }
                    }.buttonStyle(.waylineSecondary).disabled(model.nodes.measuring)
                }
            }
        }
        let fields = row.values
        let settings = NodeSettings(row.type)
        let endpoint = document.displayServer(row) + ":" + row.displayPort
        heading(String(localized: "连接信息", table: "Subscriptions"))
        WaylineCard {
            HStack {
                WaylineInfoRow(String(localized: "服务器与端口", table: "Subscriptions"), value: endpoint)
                if !endpoint.contains("••••") && !endpoint.contains("—") {
                    WaylineCopyButton(title: String(localized: "复制")) { endpoint }.labelStyle(.iconOnly)
                }
            }
            theme.listDivider
            HStack {
                let transport = fields["network"] ?? "tcp"
                WaylineInfoRow(String(localized: "传输方式", table: "Subscriptions"),
                               value: ["tcp","ws","http","h2","grpc","httpupgrade","xhttp"].contains(transport) ? transport.uppercased() : "—")
                WaylineInfoRow("TLS", value: enabled(settings.secure(fields)))
            }
            theme.listDivider
            HStack {
                WaylineInfoRow("UDP", value: fields["udp"].map { enabled($0 == "true") } ?? "—")
                if ["password","uuid","private-key","auth","token"].contains(where: { fields[$0] != nil }) {
                    WaylineInfoRow(String(localized: "认证信息", table: "Subscriptions"), value: "••••••••")
                }
            }
        }
        if !embedded {
            outgoingProxies
            owners(.groups, String(localized: "所属策略组", table: "Subscriptions"))
            otherSections
            personalReferences
        }
    }

    func enabled(_ value: Bool) -> String {
        value ? String(localized: "已启用") : String(localized: "未启用")
    }

    @ViewBuilder var groupSections: some View {
        let members = GroupSettings.list(row.values["proxies"])
        let providers = GroupSettings.list(row.values["use"])
        let searchText = SubscriptionSearch(page.query)
        let visible = members.indices.filter { searchText.matches(mask(members[$0])) }
        let visiblePools = providers.indices.filter { searchText.matches(mask(providers[$0])) }
        let limit = page.expanded || !page.query.isEmpty || page.highlight != nil ? visible.count : min(visible.count, 8)
        HStack {
            heading(String(localized: "原始成员", table: "Subscriptions"), count: members.count)
            Spacer()
            search(String(localized: "搜索成员", table: "Subscriptions"))
        }
        if !members.isEmpty {
            Text(resources.composition(row)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        }
        if !visible.isEmpty {
            LazyVStack(spacing: 0) {
                ForEach(visible.prefix(limit), id: \.self) { i in
                    let target = resources.outbound(members[i])
                    let detail = target.map { $0.kind == .groups ? resources[$0].groupType : resources[$0].protocolName } ?? ""
                    link(target, title: mask(members[i]), detail: detail)
                    theme.listDivider
                }
                if limit < visible.count {
                    Button(String(localized: "展开其余 \(visible.count - limit) 项", table: "Subscriptions")) { page.expanded = true }
                        .buttonStyle(.waylineGhost).padding(6)
                }
            }
        }
        if !visiblePools.isEmpty {
            heading(ResourceKind.proxyProviders.itemTitle, count: visiblePools.count)
            ForEach(visiblePools, id: \.self) { i in
                let target = resources.pool(providers[i])
                link(target, title: mask(providers[i]), detail: target.map { resources[$0].sourceType } ?? "")
            }
        }
        if !page.query.isEmpty && visible.isEmpty && visiblePools.isEmpty {
            WaylineEmptyState(title: String(localized: "没有匹配项"), symbol: "magnifyingglass", reset: .init { page.query = "" })
        }
        if row.includesDynamicMembers || ["filter", "exclude-filter", "exclude-type"].contains(where: { row.values[$0] != nil }) {
            heading(String(localized: "动态来源", table: "Subscriptions"))
            WaylineCard {
                if GroupSettings.includes("include-all-proxies", row.values) { Text("全部节点") }
                if GroupSettings.includes("include-all-providers", row.values) { Text("全部代理集合", tableName: "Subscriptions") }
                filterFields
            }
        }
        groupOptions
        if let options = resources.adjustment(row, in: catalog) {
            let removed = options.removed.sorted()
            HStack {
                heading(String(localized: "已有成员调整", table: "Subscriptions"), count: options.additions.count + removed.count)
                Spacer()
                if let step = impacts?.adjustment(for: token) { SubscriptionReferenceAction(step: step) }
            }
            if !options.keepOriginal { Text("未保留原始成员", tableName: "Subscriptions") }
            if options.followDefaults { Text("跟随默认节点来源", tableName: "Subscriptions") }
            if options.custom != nil { Text("自定义节点来源", tableName: "Subscriptions") }
            ForEach(options.additions, id: \.self) { id in
                let target = resources.resource(token: id)
                let builtin = id == ProxyMember.direct.id ? "DIRECT" : id == ProxyMember.reject.id ? "REJECT" : nil
                let title = target.map { resources[$0].title } ?? impacts?.name(for: id) ?? builtin ?? String(localized: "未知")
                link(target, title: title, symbol: "plus.circle.fill", prefix: String(localized: "添加"))
            }
            ForEach(removed, id: \.self) { name in
                link(resources.outbound(name), title: mask(name), symbol: "minus.circle.fill",
                     prefix: String(localized: "排除", table: "Subscriptions"))
            }
        }
    }

    @ViewBuilder private var groupOptions: some View {
        if let name = row.values["empty-fallback"] {
            link(resources.outbound(name), title: mask(name), prefix: String(localized: "空组回退", table: "Subscriptions"))
        }
        if let name = row.values["default-selected"] {
            link(resources.outbound(name), title: mask(name), prefix: String(localized: "默认成员", table: "Subscriptions"))
        }
    }

    func mask(_ value: String) -> String { document.hidesName(value) ? "••••" : value }

    @ViewBuilder var referenceSections: some View {
        if resources.count(key) == 0 {
            WaylineEmptyState(title: String(localized: "没有原始引用", table: "Subscriptions"), symbol: "link")
        }
        if key.kind == .groups { owners(.groups, String(localized: "上级策略组", table: "Subscriptions")) }
        if key.kind == .proxyProviders {
            owners(.groups, String(localized: "引用此集合的策略组", table: "Subscriptions"))
        }
        otherSections
        personalReferences
    }

    @ViewBuilder private var otherSections: some View {
        let rules = references.filter { $0.kind == .rules }
        if !rules.isEmpty {
            HStack {
                heading(String(localized: "引用规则", table: "Subscriptions"), count: rules.count)
                Spacer()
                if let showRules {
                    Button(String(localized: "查看全部规则", table: "Subscriptions"), systemImage: "arrow.up.right") {
                        showRules(Set(rules.map(\.index)))
                        dismiss()
                    }.buttonStyle(.waylineGhost)
                } else if let first = rules.first, let locate {
                    Button(String(localized: "在规则列表中定位", table: "Subscriptions"), systemImage: "arrow.up.right") {
                        locate(first)
                        dismiss()
                    }.buttonStyle(.waylineGhost)
                }
            }
            HStack {
                Text("序号").frame(width: 44, alignment: .leading)
                Text("完整规则文本", tableName: "Subscriptions")
                Spacer()
                Text("目标出口", tableName: "Subscriptions")
            }.font(theme.fonts.label).padding(.horizontal, 8).foregroundStyle(theme.colors.muted)
            ForEach(rules, id: \.self) { rule in
                let item = resources[rule]
                link(rule, title: item.title, detail: item.ruleSummary?.target ?? "—", prefix: String(rule.index + 1))
            }
        }
        owners(.nodes, ResourceKind.nodes.itemTitle)
        owners(.proxyProviders, ResourceKind.proxyProviders.itemTitle)
        owners(.ruleProviders, ResourceKind.ruleProviders.itemTitle)
        let others = resources.otherReferences(key)
        if !others.isEmpty {
            heading(String(localized: "其他引用", table: "Subscriptions"), count: others.count)
            ForEach(others.indices, id: \.self) { i in Text(others[i]) }
        }
    }

    @ViewBuilder private func owners(_ kind: ResourceKind, _ title: String) -> some View {
        let list = references.filter { $0.kind == kind }
        if !list.isEmpty {
            heading(title, count: list.count)
            ForEach(list, id: \.self) { owner in
                let item = resources[owner]
                let type = kind == .groups ? item.groupType : kind.isProvider ? item.sourceType : item.protocolName
                let use = key.kind == .proxyProviders ? " · use · " + resources.composition(item) : ""
                link(owner, title: item.title, detail: type + use, highlight: key)
            }
        }
    }

    @ViewBuilder private var personalReferences: some View {
        let items = impacts?.consumers(of: token) ?? []
        let adjustment = key.kind == .groups && resources.adjustment(row, in: catalog) != nil ? impacts?.adjustment(for: token) : nil
        let uses = items + [adjustment].compactMap { $0 }
        if !uses.isEmpty {
            HStack {
                heading(String(localized: "个人引用", table: "Subscriptions"), count: uses.count)
                Spacer()
                Text("不计入原始引用", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
            }
            ForEach(uses, id: \.id) { step in
                HStack {
                    Image(systemName: step.kind?.symbol ?? "link").foregroundStyle(theme.colors.accent)
                    Text(step.name.isEmpty ? step.kind?.title ?? "—" : step.name).lineLimit(1)
                    Spacer()
                    if !step.name.isEmpty { Text(step.kind?.title ?? "").foregroundStyle(theme.colors.muted) }
                    SubscriptionReferenceAction(step: step)
                }.padding(.horizontal, 6)
            }
        }
    }

    @ViewBuilder var outgoingProxies: some View {
        ForEach(resources.targets(key).filter { !$0.kind.isProvider }, id: \.self) { target in
            link(target, title: resources[target].title, detail: target.kind.itemTitle)
        }
    }

    @ViewBuilder var ruleSections: some View {
        heading(String(localized: "规则信息", table: "Subscriptions"))
        WaylineCard {
            WaylineInfoRow(String(localized: "原始序号", table: "Subscriptions"), value: String(row.id + 1))
            theme.listDivider
            WaylineInfoRow(String(localized: "规则类型", table: "Subscriptions"), value: row.displayType(.rules))
            let targets = resources.targets(key)
            ruleTargets(targets)
        }
        heading(String(localized: "完整规则文本", table: "Subscriptions"))
        WaylineCard {
            HStack {
                Text(verbatim: row.title).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Spacer()
                if row.title == row.yaml {
                    WaylineCopyButton(title: String(localized: "复制")) { row.yaml }.labelStyle(.iconOnly)
                } else {
                    Text("敏感信息已隐藏", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
                }
            }
        }
    }

    @ViewBuilder private func ruleTargets(_ targets: [ResourceKey]) -> some View {
        if row.ruleSummary != nil && row.type != "RULE-SET" {
            WaylineInfoRow(String(localized: "匹配内容", table: "Subscriptions"), value: row.condition)
        }
        ForEach(targets.filter { $0.kind == .ruleProviders }, id: \.self) { target in
            link(target, title: resources[target].title, prefix: String(localized: "匹配规则集", table: "Subscriptions"))
        }
        if let target = targets.first(where: { !$0.kind.isProvider }) {
            link(target, title: resources[target].title, prefix: String(localized: "目标出口", table: "Subscriptions"))
        } else if let name = row.ruleSummary?.target {
            WaylineInfoRow(String(localized: "目标出口", table: "Subscriptions"), value: name)
        }
    }
}
