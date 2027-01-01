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

struct RuleDetail: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) private var theme
    @ViewState private var inspected: ServiceInspection?
    @ViewState private var expanded = Set<RuleEditorField>()
    @ViewState private var preview = false
    @ViewState private var comparing = false
    @ViewState private var linking: PersonalRule?
    let model: OverviewModel
    let rule: PersonalRule
    let search: RuleSearch
    let owner: PersonalRule?
    let showOwner: (() -> Void)?
    let warning: String?
    let filtering: Bool
    let locate: (UUID) -> Void
    let promote: (RulePromotion) -> Void
    let link: (PersonalRule, [String]) -> Void
    let edit: () -> Void
    let ports: () -> Void
    let change: (RuleCondition) -> Void
    let remove: (RuleCondition, String) -> Void
    let follow: () -> Void
    let choose: (PersonalRule.Exit) -> Void

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                let failure = model.ruleFailure(for: rule, owner: owner)
                if failure == nil, let warning { WaylineNotice(warning) }
                if let item = model.personal.coverage[rule.id], let earlier = model.personal.value.editableRules.rule(id: item.earlier) {
                    coverage(item, earlier: earlier)
                }
                if !rule.supportsQuickBlock {
                    HStack(spacing: theme.metrics.small) {
                        Text("流量出口", tableName: "Rules").font(theme.fonts.section)
                        RuleExitHelp()
                        Spacer(minLength: 0)
                        if let showOwner {
                            if rule.hasCustomExit {
                                Button(String(localized: "恢复跟随规则组", table: "Rules"), action: follow)
                                    .buttonStyle(.waylineGhost).controlSize(.small)
                            }
                            Button(String(localized: "查看规则组", table: "Rules"), action: showOwner)
                                .buttonStyle(.waylineGhost).controlSize(.small)
                        } else {
                            RuleSelectionButton(model: model, rule: rule, choose: choose)
                        }
                    }
                    RuleOutletCard(model: model, rule: rule, search: search, owner: owner, choose: choose)
                    theme.listDivider.padding(.top, 4)
                    let match = RuleMatchSummary(rule)
                    VStack(alignment: .leading, spacing: theme.metrics.small) {
                        HStack {
                            Text("匹配条件").font(theme.fonts.section).fixedSize()
                            Spacer()
                            Button(String(localized: "匹配预览"), systemImage: "eye") { preview = true }
                                .buttonStyle(.waylineGhost)
                                .popover(isPresented: $preview) {
                                    let outlet = model.outlet(rule.exit)
                                    RuleMatchPreview(match: match, services: model.personal.value.services, outlet: outlet) {
                                        model.core.preview(rule, target: outlet.title)
                                    }
                                }
                        }
                        search.text(match.summary(model.personal.value.services))
                            .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(spacing: 0) {
                    if !rule.supportsQuickBlock {
                        applications
                        theme.listDivider
                    }
                    if let ids = rule.serviceIDs, !ids.isEmpty {
                        HStack(spacing: theme.metrics.medium) {
                            WaylineSectionIcon("link", .indigo).frame(width: 24)
                            Text("关联服务", tableName: "Rules").font(theme.fonts.section).fixedSize()
                            ServiceTags(services: model.personal.value.services, ids: ids, inspect: { inspected = ServiceInspection(id: $0) }, search: search)
                            Spacer(minLength: 0)
                            Button { linking = rule } label: { Image(systemName: "plus") }
                                .buttonStyle(.waylineIcon).accessibilityLabel(String(localized: "关联服务", table: "Rules"))
                                .help(String(localized: "关联服务", table: "Rules"))
                        }.padding(.vertical, theme.metrics.small)
                        theme.listDivider
                    }
                    addresses
                    if rule.hasServices {
                        theme.listDivider
                        let excluded = rule.excludedAddresses ?? []
                        group(String(localized: "已排除地址", table: "Rules"), field: .exclusions, info: "", add: .exclusion(nil),
                              matches: search.exclusions, total: excluded.count) { index in
                            addressItem(excluded[index], condition: .exclusion(index))
                        }
                    }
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
        .sheet(item: $linking) { original in
            ServiceLibrary(model: model, linked: original.serviceIDs ?? [], attach: { ids in link(original, ids) })
        }
        .onChange(of: search.query) { expanded.removeAll() }
    }

    private func coverage(_ item: RuleCoverage.Warning, earlier: PersonalRule) -> some View {
        let title = item.complete ? String(localized: "已被「\(earlier.name)」完全覆盖", table: "Rules")
            : String(localized: "与「\(earlier.name)」部分重叠", table: "Rules")
        let message = item.complete ? String(localized: "按当前顺序，符合此规则的连接会先匹配前面的规则。", table: "Rules")
            : String(localized: "部分连接可能先匹配前面的规则，其他连接仍可匹配此规则。", table: "Rules")
        return WaylineNotice(message, kind: item.complete ? .warning : .info, title: title) {
            Button(String(localized: "对照规则", table: "Rules")) { comparing = true }
                .buttonStyle(.waylineSecondary)
                .popover(isPresented: $comparing) {
                    RuleComparison(model: model, rows: model.personal.value.editableRules, earlier: earlier, current: rule,
                                   evidence: item.complete ? .complete : .partial, locate: { locate(earlier.id) },
                                   edit: edit, clearFilter: filtering ? { locate(rule.id) } : nil, promote: promote)
                }
        }
    }

    private var applications: some View {
        let apps = rule.applications
        let info = apps.isEmpty ? String(localized: "任意应用", table: "Rules")
            : apps.count == 1 ? "" : String(localized: "匹配任一应用", table: "Rules")
        return group(String(localized: "应用程序"), field: .apps, info: info, add: .application(nil),
                     matches: search.applications, total: apps.count) { index in
            let app = apps[index]
            item(appName(app), value: app.value, tag: app.scopeTitle, wildcard: app.isWildcard, condition: .application(index)) {
                switch app {
                case .bundle(let path), .executable(let path): ApplicationIcon(path: path, size: 24)
                default: ProcessArtwork.terminal.frame(width: 24, height: 24)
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
        let name = rule.hasServices ? String(localized: "自定义地址", table: "Rules") : String(localized: "目标地址")
        let info = rule.addresses.isEmpty && !rule.hasServices ? String(localized: "任意地址", table: "Rules") : ""
        return group(name, field: .hosts, info: info, add: .address(nil),
                     matches: search.addresses, total: rule.addresses.count) { index in
            addressItem(rule.addresses[index], condition: .address(index))
        }
    }

    private func addressItem(_ address: String, condition: RuleCondition) -> some View {
        let network = address.contains("/") || ServerRegion.isIP(address)
        let kind = network ? (address.contains("/") ? String(localized: "网段", table: "Rules") : String(localized: "IP 地址")) :
            (address.hasPrefix("+.") ? String(localized: "此域名及子域名", table: "Rules") : address.hasPrefix("*.") ? String(localized: "仅子域名", table: "Rules") : String(localized: "精确域名", table: "Rules"))
        return item(address, value: address, tag: kind, wildcard: !network && address.hasPrefix("*."), condition: condition) {
            theme.colors.muted.opacity(0.32).frame(width: 2, height: 26)
        }
    }

    private var emptyBlocklist: some View {
        WaylineEmptyState(title: String(localized: "暂无拦截地址", table: "Rules"), symbol: "globe", artwork: RoutingGlyph.globe.image,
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
                RuleEditorField.ports.icon.frame(width: 24)
                Text("端口与协议", tableName: "Rules").font(theme.fonts.section)
                Spacer(minLength: 4)
                search.text(rule.ports.isEmpty && rule.transport == .any ? String(localized: "不限", table: "Rules") : port + " · " + transport).multilineTextAlignment(.trailing)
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
        let previewCount = 3
        let limited = !showAll && matches.isEmpty && total > previewCount
        let indices = canFilter && !showAll ? matches : Array(0..<(limited ? previewCount : total))
        let heading = HStack(spacing: theme.metrics.small) {
            title(name, field: field)
            if !matches.isEmpty {
                WaylineTag(String(localized: "匹配 \(matches.count) / \(total)", table: "Rules"), kind: .highlighted, size: .regular)
            } else if total > 0 || rule.supportsQuickBlock || field == .exclusions {
                WaylineCountBadge(total, inline: true)
            }
        }
        let controls = HStack(spacing: theme.metrics.small) {
            if canFilter {
                Button(showAll ? String(localized: "仅看匹配", table: "Rules") : String(localized: "显示全部", table: "Rules")) {
                    if showAll { expanded.remove(field) } else { expanded.insert(field) }
                }.buttonStyle(.waylineGhost).controlSize(.small)
                Divider().frame(height: 14)
            } else if !info.isEmpty && matches.isEmpty && !rule.supportsQuickBlock {
                Text(info).foregroundStyle(theme.colors.muted).font(theme.fonts.compactBody).multilineTextAlignment(.trailing)
            }
            if field == .hosts && !rule.addresses.isEmpty {
                WaylineCopyButton(title: String(localized: "复制全部地址", table: "Rules")) {
                    rule.addresses.joined(separator: "\n")
                }.buttonStyle(.waylineIcon).controlSize(.regular)
            }
            if rule.isEmptyBlocklist {
                EmptyView()
            } else if rule.supportsQuickBlock && !canFilter {
                Button(String(localized: "添加地址", table: "Rules"), systemImage: "plus") { change(add) }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            } else {
                Button { change(add) } label: { Image(systemName: "plus").font(theme.fonts.rowIcon) }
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
                if matches.isEmpty && total > previewCount {
                    Button(showAll ? String(localized: "收起", table: "Rules") : String(localized: "显示全部 \(total) 项", table: "Rules")) {
                        if showAll { expanded.remove(field) } else { expanded.insert(field) }
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 24 + theme.metrics.medium).padding(.vertical, 6)
                }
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
