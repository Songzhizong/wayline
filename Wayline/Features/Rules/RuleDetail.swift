import SwiftUI
import WaylineDomain

struct RuleGlyph: View {
    let rule: PersonalRule
    let size: CGFloat

    var body: some View {
        if case .bundle(let path) = rule.applications.first {
            ApplicationIcon(path: path, size: size)
        } else {
            Image(systemName: symbol).resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(rule.exit == .reject ? theme.colors.error : theme.colors.accent)
                .accessibilityHidden(true)
        }
    }

    @Environment(\.wayline) private var theme
    private var symbol: String {
        if rule.exit == .reject { return "minus.circle.fill" }
        if !rule.applications.isEmpty { return "terminal" }
        if let address = rule.addresses.first {
            return address.contains("/") || ServerRegion.isIP(address) ? "network" : "globe"
        }
        return "point.3.connected.trianglepath.dotted"
    }
}

private struct ApplicationIcon: View {
    let path: String
    let size: CGFloat
    @ViewState private var icon: NSImage?

    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable() }
            else { Image(systemName: "app").foregroundStyle(.secondary) }
        }.frame(width: size, height: size)
            .onChange(of: path, initial: true) { _, path in
                icon = NSWorkspace.shared.icon(forFile: path)
            }.accessibilityHidden(true)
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
                Divider()
                if let warning { WaylineNotice(warning) }
                HStack {
                    Text("匹配条件").font(theme.fonts.cardTitle)
                    Spacer()
                    Text("以下条件需同时满足", tableName: "Rules").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
                VStack(spacing: theme.metrics.medium) {
                    applications
                    addresses
                    portRow
                }
                Text("流量出口", tableName: "Rules").font(theme.fonts.cardTitle).padding(.top, theme.metrics.small)
                RuleOutletCard(model: model, rule: rule, choose: choose)
            }
            .padding(theme.metrics.large)
        }
    }

    private var header: some View {
        HStack(spacing: theme.metrics.small) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    RuleGlyph(rule: rule, size: 26)
                    Text(verbatim: rule.name).font(theme.fonts.itemTitle)
                        .lineLimit(2).truncationMode(.middle).help(rule.name)
                }
                HStack(spacing: theme.metrics.small) {
                    WaylineStatusBadge(rule.enabled ? .init(String(localized: "已启用"), .success) : .init(String(localized: "已停用"), .neutral),
                                       style: .inline, marker: .dot)
                    Divider().frame(height: 14)
                    Text("优先级 \(priority)", tableName: "Rules").monospacedDigit()
                }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
            Spacer(minLength: 0)
            Button(String(localized: "编辑规则", table: "Rules"), systemImage: "pencil", action: edit)
                .buttonStyle(.waylineSecondary).controlSize(.regular).fixedSize()
            Menu(content: actions) { Image(systemName: "ellipsis") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineIcon)
                .accessibilityLabel(String(localized: "更多规则操作", table: "Rules")).help(String(localized: "更多规则操作", table: "Rules"))
        }
    }

    private var applications: some View {
        let apps = rule.applications
        return group(String(localized: "应用程序"), symbol: "app", info: apps.isEmpty ? String(localized: "任意应用", table: "Rules") : String(localized: "匹配任一应用", table: "Rules"),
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
        group(String(localized: "目标地址"), symbol: "globe", info: rule.addresses.isEmpty ? String(localized: "任意地址", table: "Rules") : String(localized: "匹配任一地址", table: "Rules"),
              add: .address(nil)) {
            ForEach(Array(rule.addresses.enumerated()), id: \.offset) { index, address in
                let network = address.contains("/") || ServerRegion.isIP(address)
                let kind = network ? (address.contains("/") ? String(localized: "网段", table: "Rules") : String(localized: "IP 地址")) :
                    (address.hasPrefix("*.") ? String(localized: "通配域名", table: "Rules") : String(localized: "精确域名", table: "Rules"))
                item(address, value: address, tag: kind, wildcard: !network && address.hasPrefix("*."), condition: .address(index)) {
                    Image(systemName: network ? "network" : "globe")
                }
            }
        }
    }

    private var portRow: some View {
        let port = rule.ports.isEmpty ? String(localized: "任意端口", table: "Rules") : rule.ports
        let transport = rule.transport == .any ? String(localized: "不限协议", table: "Rules") : rule.transport.rawValue
        return Button(action: ports) {
            HStack {
                title(String(localized: "端口与协议", table: "Rules"), symbol: "point.3.connected.trianglepath.dotted")
                Spacer(minLength: 4)
                Text(verbatim: port + " · " + transport).multilineTextAlignment(.trailing)
                    .foregroundStyle(theme.colors.muted).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted)
            }.padding(.vertical, 6).frame(minHeight: 46).contentShape(Rectangle())
        }.buttonStyle(.plain).modifier(ConditionPanel())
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
                Text(info).foregroundStyle(theme.colors.muted).font(theme.fonts.body)
                Button { change(add) } label: { Image(systemName: "plus") }
                    .buttonStyle(.waylineIcon).controlSize(.regular)
                    .accessibilityLabel(add.title).help(add.title)
            }.frame(minHeight: 46)
            items()
        }.modifier(ConditionPanel())
    }

    private func item<Icon: View>(_ name: String, value: String, tag: String, wildcard: Bool, condition: RuleCondition,
                                 @ViewBuilder icon: () -> Icon) -> some View {
        return VStack(spacing: 0) {
            theme.listDivider
            HStack(spacing: theme.metrics.medium) {
                icon().font(theme.fonts.fieldIcon).foregroundStyle(theme.colors.muted).frame(width: 24)
                Text(verbatim: name).textSelection(.enabled).help(value).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                WaylineTag(tag, kind: wildcard ? .highlighted : .neutral).fixedSize()
                WaylineRowActions(name: name) {
                    Button("编辑…") { change(condition) }
                    Button("复制") { WaylineClipboard.write(value) }
                    Divider()
                    Button("移除…", role: .destructive) { remove(condition, name) }
                }
            }.padding(.leading, theme.metrics.large).padding(.vertical, 3)
                .waylineListRow(.comfortable, interactive: false)
        }
    }
}

private struct ConditionPanel: ViewModifier {
    @Environment(\.wayline) private var theme

    func body(content: Content) -> some View {
        content.padding(.horizontal, theme.metrics.large).waylineListContainer()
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
