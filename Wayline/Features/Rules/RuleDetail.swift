import SwiftUI
import WaylineDomain

extension PersonalRule {
    var addressCountTitle: String {
        addresses.count == 1 ? String(localized: "1 个地址", table: "Rules")
            : String(localized: "\(addresses.count) 个地址", table: "Rules")
    }
}

struct RuleDetail<Actions: View>: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let rule: PersonalRule
    let priority: Int
    let warning: String?
    let edit: () -> Void
    let ports: () -> Void
    let change: (RuleCondition) -> Void
    let remove: (RuleCondition, String) -> Void
    let choose: (PersonalRule.Exit) -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.large) {
                header
                theme.listDivider
                if let warning { WaylineNotice(warning) }
                Text("流量出口", tableName: "Rules").font(theme.fonts.cardTitle)
                RuleOutletCard(model: model, rule: rule, choose: choose)
                if !rule.supportsQuickBlock {
                    HStack {
                        Text("匹配条件").font(theme.fonts.cardTitle).fixedSize()
                        Spacer()
                        Text("以下条件需同时满足", tableName: "Rules").font(theme.fonts.compactBody)
                            .foregroundStyle(theme.colors.muted).multilineTextAlignment(.trailing)
                    }
                    .padding(.top, theme.metrics.small)
                }
                VStack(spacing: 0) {
                    if !rule.supportsQuickBlock {
                        applications
                        theme.listDivider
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
            .padding(theme.metrics.section)
        }
    }

    private var header: some View {
        HStack(spacing: theme.metrics.medium) {
            RuleGlyph(rule).icon(size: 60)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: rule.name).font(theme.fonts.sheetTitle)
                    .lineLimit(2).truncationMode(.middle).help(rule.name)
                HStack(spacing: theme.metrics.small) {
                    WaylineStatusBadge(rule.enabled ? .init(String(localized: "已启用"), .success) : .init(String(localized: "已停用"), .neutral),
                                       style: .inline, marker: .dot)
                    Divider().frame(height: 14)
                    Text("优先级 \(priority)", tableName: "Rules").monospacedDigit()
                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).fixedSize()
            }
            Spacer(minLength: 0)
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
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineSecondary).controlSize(.regular)
                .accessibilityLabel(String(localized: "更多规则操作", table: "Rules")).help(String(localized: "更多规则操作", table: "Rules"))
        }
    }

    private var applications: some View {
        let apps = rule.applications
        return group(String(localized: "应用程序"), symbol: "square.grid.2x2", info: apps.isEmpty ? String(localized: "任意应用", table: "Rules") : String(localized: "匹配任一应用", table: "Rules"),
                     add: .application(nil)) {
            ForEach(Array(apps.enumerated()), id: \.offset) { index, app in
                item(appName(app), value: app.value, tag: app.scopeTitle, wildcard: app.isWildcard, condition: .application(index)) {
                    switch app {
                    case .bundle(let path), .executable(let path): ApplicationIcon(path: path, size: 24)
                    default: Image(systemName: "terminal")
                    }
                }
            }
        }
    }

    private func appName(_ app: PersonalRule.Application) -> String {
        if case .bundle(let path) = app { return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
        return app.value
    }

    private var addresses: some View {
        let info = rule.isEmptyBlocklist ? String(localized: "名单为空，不会拦截任何连接。", table: "Rules")
            : rule.addresses.isEmpty ? String(localized: "任意地址", table: "Rules") : String(localized: "匹配任一地址", table: "Rules")
        return group(String(localized: "目标地址"), symbol: "globe", info: info, add: .address(nil)) {
            ForEach(Array(rule.addresses.enumerated()), id: \.offset) { index, address in
                let network = address.contains("/") || ServerRegion.isIP(address)
                let kind = network ? (address.contains("/") ? String(localized: "网段", table: "Rules") : String(localized: "IP 地址")) :
                    (address.hasPrefix("*.") ? String(localized: "通配域名", table: "Rules") : String(localized: "精确域名", table: "Rules"))
                item(address, value: address, tag: kind, wildcard: !network && address.hasPrefix("*."), condition: .address(index)) {
                    theme.colors.muted.opacity(0.32).frame(width: 2, height: 26)
                }
            }
        }
    }

    private var portRow: some View {
        let port = rule.ports.isEmpty ? String(localized: "任意端口", table: "Rules") : rule.ports
        let transport = rule.transport == .any ? String(localized: "不限协议", table: "Rules") : rule.transport.rawValue
        return Button(action: ports) {
            HStack {
                title(String(localized: "端口与协议", table: "Rules"), symbol: "point.topleft.down.to.point.bottomright.curvepath")
                Spacer(minLength: 4)
                Text(verbatim: port + " · " + transport).multilineTextAlignment(.trailing)
                    .foregroundStyle(theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted).frame(width: theme.metrics.secondaryHeight)
            }.padding(.vertical, 6).frame(minHeight: theme.metrics.rowHeight).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func title(_ name: String, symbol: String) -> some View {
        HStack(spacing: theme.metrics.medium) {
            Image(systemName: symbol).font(theme.fonts.rowIcon).foregroundStyle(theme.colors.accent)
                .frame(width: 24).accessibilityHidden(true)
            Text(name).font(theme.fonts.section)
        }.fixedSize().accessibilityAddTraits(.isHeader)
    }

    private func group<Items: View>(_ name: String, symbol: String, info: String, add: RuleCondition,
                                    @ViewBuilder items: () -> Items) -> some View {
        LazyVStack(spacing: 0) {
            HStack {
                title(name, symbol: symbol)
                Spacer(minLength: 0)
                Text(info).foregroundStyle(theme.colors.muted).font(theme.fonts.body).multilineTextAlignment(.trailing)
                Button { change(add) } label: { Image(systemName: "plus").foregroundStyle(theme.colors.accent).font(theme.fonts.rowIcon) }
                    .buttonStyle(.waylineIcon).controlSize(.regular)
                    .accessibilityLabel(add.title).help(add.title)
            }.frame(minHeight: theme.metrics.rowHeight)
            items()
        }
    }

    private func item<Icon: View>(_ name: String, value: String, tag: String, wildcard: Bool, condition: RuleCondition,
                                 @ViewBuilder icon: () -> Icon) -> some View {
        return VStack(spacing: 0) {
            theme.listDivider.padding(.leading, 24 + theme.metrics.medium)
            HStack(spacing: theme.metrics.medium) {
                icon().font(theme.fonts.fieldIcon).foregroundStyle(theme.colors.muted).frame(width: 24)
                Text(verbatim: name).font(theme.fonts.input.weight(.medium))
                    .textSelection(.enabled).help(value).fixedSize(horizontal: false, vertical: true)
                WaylineTag(tag, kind: wildcard ? .highlighted : .neutral).fixedSize()
                Spacer(minLength: 0)
                WaylineRowActions(name: name) {
                    Button("编辑…") { change(condition) }
                    Button("复制") { WaylineClipboard.write(value) }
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
