import SwiftUI
import WaylineDomain

extension PersonalRule {
    func serviceSummary(_ catalog: RoutingServices) -> String {
        let ids = serviceIDs ?? []
        var parts = ids.map(catalog.name)
        if ids.count == 1, parts.first == name, let id = ids.first, let rows = catalog.entries[id] {
            parts = [rows.count == 1 ? String(localized: "1 个地址", table: "Rules")
                     : String(localized: "\(rows.count) 个地址", table: "Rules")]
        }
        var summary = parts.joined(separator: ", ")
        if !addresses.isEmpty { summary += " · +\(addresses.count)" }
        if let excludedAddresses, !excludedAddresses.isEmpty { summary += " · −\(excludedAddresses.count)" }
        return summary
    }

    var addressCountTitle: String {
        addresses.count == 1 ? String(localized: "1 个地址", table: "Rules")
            : String(localized: "\(addresses.count) 个地址", table: "Rules")
    }
}

struct RuleDetail<Actions: View>: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) private var theme
    @ViewState private var inspected: ServiceInspection?
    @ViewState private var expanded = Set<RuleEditorField>()
    let model: OverviewModel
    let rule: PersonalRule
    let search: RuleSearch
    let priority: Int
    let hits: RuleHitSummary
    let owner: PersonalRule?
    let showOwner: (() -> Void)?
    let warning: String?
    let verify: () -> Void
    let edit: () -> Void
    let ports: () -> Void
    let change: (RuleCondition) -> Void
    let remove: (RuleCondition, String) -> Void
    let choose: (PersonalRule.Exit) -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                header
                theme.listDivider
                let failure = model.ruleFailure(for: rule, owner: owner)
                if failure == nil, let warning { WaylineNotice(warning) }
                if !rule.supportsQuickBlock {
                    HStack(spacing: theme.metrics.small) {
                        WaylineSectionIcon.groups
                        Text("流量出口", tableName: "Rules").font(theme.fonts.section)
                        RuleExitHelp()
                        if owner == nil {
                            RuleSelectionButton(model: model, rule: rule, choose: choose)
                        }
                    }
                    RuleOutletCard(model: model, rule: rule, search: search, owner: owner, showOwner: showOwner, choose: choose)
                    if let failure, failure.isOutlet { WaylineNotice(failure.message, kind: .error) }
                    HStack {
                        Text("匹配条件").font(theme.fonts.section).fixedSize()
                        Spacer()
                        Text("以下条件需同时满足", tableName: "Rules").font(theme.fonts.compactBody)
                            .foregroundStyle(theme.colors.muted).multilineTextAlignment(.trailing)
                    }
                    .padding(.top, theme.metrics.small)
                }
                if let failure, !failure.isOutlet {
                    WaylineNotice(failure.message, kind: .error) {
                        Button(String(localized: "编辑规则", table: "Rules"), action: edit)
                    }
                }
                VStack(spacing: 0) {
                    if !rule.supportsQuickBlock {
                        applications
                        theme.listDivider
                    }
                    if let ids = rule.serviceIDs, !ids.isEmpty {
                        VStack(alignment: .leading, spacing: theme.metrics.small) {
                            Text("关联服务", tableName: "Rules").font(theme.fonts.label)
                            ServiceTags(services: model.personal.value.services, ids: ids, inspect: { inspected = ServiceInspection(id: $0) })
                            HStack {
                                Text("已排除地址", tableName: "Rules").font(theme.fonts.label)
                                WaylineCountBadge(rule.excludedAddresses?.count ?? 0, inline: true)
                                Spacer()
                                Button { change(.exclusion(nil)) } label: { Image(systemName: "plus") }
                                    .buttonStyle(.waylineIcon).accessibilityLabel(String(localized: "添加排除地址", table: "Rules"))
                            }
                            if let excluded = rule.excludedAddresses {
                                ForEach(excluded.indices, id: \.self) { index in
                                    addressItem(excluded[index], condition: .exclusion(index))
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, theme.metrics.small)
                    }
                    addresses
                    if !rule.supportsQuickBlock {
                        theme.listDivider
                        portRow
                    }
                }
                .padding(.horizontal, theme.metrics.large)
                .waylineCardSurface(.compact)
            }
            .padding(theme.metrics.large)
        }
        .sheet(item: $inspected) { selection in
            ServiceLibrary(model: model, inspect: selection.id)
        }
        .onChange(of: search.query) { expanded.removeAll() }
    }

    private var header: some View {
        HStack(spacing: theme.metrics.small) {
            RuleGlyph(rule).icon(size: theme.metrics.detailIcon)
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                search.text(rule.name).font(theme.fonts.contentTitle)
                    .lineLimit(2).truncationMode(.middle).help(rule.name)
                HStack(spacing: theme.metrics.small) {
                    WaylineStatusBadge(rule.enabled && owner?.enabled != false ? .init(String(localized: "已启用"), .success) : .init(String(localized: "已停用"), .neutral),
                                       style: .inline, marker: .dot)
                    Divider().frame(height: 14)
                    if let owner {
                        Text(owner.enabled ? String(localized: "组优先级 \(priority)", table: "Rules") : String(localized: "规则组已停用", table: "Rules"))
                    } else if rule.supportsQuickBlock {
                        Text("最高优先级", tableName: "Rules")
                        Divider().frame(height: 14)
                        search.text(RuleSearch.blockAction)
                    } else {
                        Text("优先级 \(priority)", tableName: "Rules").monospacedDigit()
                    }
                    Divider().frame(height: 14)
                    hits
                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            VerificationButton(perform: verify)
            if !rule.supportsQuickBlock {
                Button(action: edit) {
                    ViewThatFits(in: .horizontal) {
                        Label(String(localized: "编辑规则", table: "Rules"), systemImage: "pencil").fixedSize()
                        Image(systemName: "pencil")
                    }
                }
                .buttonStyle(.waylineSecondary).controlSize(.regular).layoutPriority(-1)
                .accessibilityLabel(String(localized: "编辑规则", table: "Rules"))
                .help(String(localized: "编辑规则", table: "Rules"))
            }
            Menu(content: actions) { Image(systemName: "ellipsis") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineIcon).controlSize(.small)
                .accessibilityLabel(String(localized: "更多规则操作", table: "Rules")).help(String(localized: "更多规则操作", table: "Rules"))
        }
    }

    private var applications: some View {
        let apps = rule.applications
        let info = apps.isEmpty ? String(localized: "任意应用", table: "Rules") : String(localized: "匹配任一应用", table: "Rules")
        return group(String(localized: "应用程序"), field: .apps, info: info, add: .application(nil),
                     matches: search.applications, total: apps.count) { index in
            let app = apps[index]
            item(appName(app), value: app.value, tag: app.scopeTitle, wildcard: app.isWildcard, condition: .application(index)) {
                switch app {
                case .bundle(let path), .executable(let path): ApplicationIcon(path: path, size: 24)
                default: Image(systemName: "terminal")
                }
            }
        }
    }

    private func appName(_ app: PersonalRule.Application) -> String {
        guard case .bundle(let path) = app else { return app.value }
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        if !search.query.isEmpty && !name.localizedCaseInsensitiveContains(search.query)
            && path.localizedCaseInsensitiveContains(search.query) { return path }
        return name
    }

    private var addresses: some View {
        let info = rule.hasServices ? String(localized: "自定义地址", table: "Rules") : rule.addresses.isEmpty ? String(localized: "任意地址", table: "Rules") : String(localized: "匹配任一地址", table: "Rules")
        return group(String(localized: "目标地址"), field: .hosts, info: info, add: .address(nil),
                     matches: search.addresses, total: rule.addresses.count) { index in
            addressItem(rule.addresses[index], condition: .address(index))
        }
    }

    private func addressItem(_ address: String, condition: RuleCondition) -> some View {
        let network = address.contains("/") || ServerRegion.isIP(address)
        let kind = network ? (address.contains("/") ? String(localized: "网段", table: "Rules") : String(localized: "IP 地址")) :
            (address.hasPrefix("+.") ? String(localized: "域名后缀", table: "Rules") : address.hasPrefix("*.") ? String(localized: "通配域名", table: "Rules") : String(localized: "精确域名", table: "Rules"))
        return item(address, value: address, tag: kind, wildcard: !network && address.hasPrefix("*."), condition: condition) {
            theme.colors.muted.opacity(0.32).frame(width: 2, height: 26)
        }
    }

    private var emptyBlocklist: some View {
        WaylineEmptyState(title: String(localized: "暂无拦截地址", table: "Rules"), symbol: "globe",
                          detail: String(localized: "添加域名、IP 地址或网段进行拦截", table: "Rules"), size: .standard) {
            Button(String(localized: "添加地址", table: "Rules"), systemImage: "plus") { change(.address(nil)) }
                .buttonStyle(.waylinePrimary).controlSize(.regular)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, theme.metrics.large)
    }

    private var portRow: some View {
        let port = rule.ports.isEmpty ? String(localized: "任意端口", table: "Rules") : rule.ports
        let transport = rule.transport == .any ? String(localized: "不限协议", table: "Rules") : rule.transport.rawValue
        return Button(action: ports) {
            HStack {
                title(String(localized: "端口与协议", table: "Rules"), field: .ports)
                Spacer(minLength: 4)
                search.text(port + " · " + transport).multilineTextAlignment(.trailing)
                    .foregroundStyle(theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted).frame(width: theme.metrics.secondaryHeight)
            }.padding(.vertical, 6).frame(minHeight: theme.metrics.rowHeight).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func title(_ name: String, field: RuleEditorField) -> some View {
        HStack(spacing: theme.metrics.medium) {
            field.icon.frame(width: 24)
            Text(name).font(theme.fonts.section)
        }.fixedSize().accessibilityAddTraits(.isHeader)
    }

    private func group<Item: View>(_ name: String, field: RuleEditorField, info: String, add: RuleCondition,
                                   matches: [Int], total: Int, @ViewBuilder item: @escaping (Int) -> Item) -> some View {
        let showAll = expanded.contains(field)
        let canFilter = !matches.isEmpty && matches.count < total
        let indices = canFilter && !showAll ? matches : Array(0..<total)
        let heading = HStack(spacing: theme.metrics.small) {
            title(name, field: field)
            if !matches.isEmpty {
                WaylineTag(String(localized: "匹配 \(matches.count) / \(total)", table: "Rules"), kind: .highlighted, size: .regular)
            } else if rule.supportsQuickBlock {
                WaylineCountBadge(total, inline: true)
            }
        }
        let controls = HStack(spacing: theme.metrics.small) {
            if canFilter {
                Button(showAll ? String(localized: "仅看匹配", table: "Rules") : String(localized: "显示全部", table: "Rules")) {
                    if showAll { expanded.remove(field) } else { expanded.insert(field) }
                }.buttonStyle(.waylineGhost).controlSize(.small)
                Divider().frame(height: 14)
            } else if matches.isEmpty && !rule.supportsQuickBlock {
                Text(info).foregroundStyle(theme.colors.muted).font(theme.fonts.compactBody).multilineTextAlignment(.trailing)
            }
            if field == .hosts && !rule.addresses.isEmpty {
                WaylineCopyButton(title: String(localized: "复制全部地址", table: "Rules")) {
                    rule.addresses.joined(separator: "\n")
                }.buttonStyle(.waylineIcon).controlSize(.regular)
            }
            if rule.supportsQuickBlock && !canFilter {
                Button(String(localized: "添加地址", table: "Rules"), systemImage: "plus") { change(add) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            } else {
                Button { change(add) } label: { Image(systemName: "plus").foregroundStyle(theme.colors.accent).font(theme.fonts.rowIcon) }
                    .buttonStyle(.waylineIcon).controlSize(.regular)
                    .accessibilityLabel(add.title).help(add.title)
            }
        }
        return LazyVStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { heading.fixedSize(); Spacer(minLength: 0); controls.fixedSize() }
                VStack(alignment: .leading, spacing: 0) {
                    heading
                    controls.frame(maxWidth: .infinity, alignment: .trailing)
                }.padding(.vertical, theme.metrics.small)
            }.frame(minHeight: theme.metrics.rowHeight)
            if field == .hosts && rule.isEmptyBlocklist {
                theme.listDivider
                emptyBlocklist
            } else {
                ForEach(indices, id: \.self, content: item)
            }
        }
    }

    private func item<Icon: View>(_ name: String, value: String, tag: String, wildcard: Bool, condition: RuleCondition,
                                 @ViewBuilder icon: () -> Icon) -> some View {
        return VStack(spacing: 0) {
            theme.listDivider.padding(.leading, 24 + theme.metrics.medium)
            HStack(spacing: theme.metrics.medium) {
                icon().font(theme.fonts.fieldIcon).foregroundStyle(theme.colors.muted).frame(width: 24)
                search.text(name).font(theme.fonts.compactBody.weight(.medium))
                    .textSelection(.enabled).help(value).fixedSize(horizontal: false, vertical: true)
                WaylineTag(tag, kind: wildcard ? .highlighted : .neutral).fixedSize()
                Spacer(minLength: 0)
                WaylineRowActions(name: name) {
                    Button("编辑…") { change(condition) }
                    Button("复制") { notify.copy(value) }
                    Divider()
                    Button("移除…", role: .destructive) { remove(condition, name) }
                }
            }.padding(.vertical, 3)
                .waylineListRow(.comfortable, interactive: false)
        }
    }
}

private extension PersonalRule.Application {
    var isWildcard: Bool {
        switch self {
        case .namePattern, .pathPattern: true
        default: false
        }
    }
}
