import SwiftUI

enum Destination: String, CaseIterable, Identifiable {
    case overview = "概览", proxies = "代理"
    case subscriptions = "配置来源", rules = "分流规则", dns = "DNS"
    case connections = "连接", logs = "日志"
    case settings = "设置"

    var id: Self { self }
    var localizedTitle: String {
        switch self {
        case .proxies: String(localized: "navigation.proxies", defaultValue: "Proxies", table: "Navigation")
        case .subscriptions: String(localized: "navigation.profiles", defaultValue: "Subscriptions", table: "Navigation")
        default: NSLocalizedString(rawValue, comment: "")
        }
    }

    var icon: String {
        switch self {
        case .overview: "gauge.with.dots.needle.50percent"
        case .proxies: "square.3.layers.3d"
        case .connections: "waveform.path.ecg"
        case .logs: "doc.text"
        case .subscriptions: "tray.full"
        case .dns: "globe"
        case .rules: "slider.horizontal.3"
        case .settings: "gearshape"
        }
    }

    fileprivate var sidebarColor: Color {
        switch self {
        case .overview: .blue
        case .proxies: .indigo
        case .subscriptions: .orange
        case .rules: .purple
        case .dns: .cyan
        case .connections: .green
        case .logs: Color.blue.mix(with: .gray, by: 0.6)
        case .settings: .gray
        }
    }
}

struct MainSidebar: View {
    @Environment(\.wayline) private var theme
    let updates: SoftwareUpdate
    @Binding var selection: Destination

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                WaylineBrandLogo(size: 36)
                Text("Wayline").font(theme.fonts.itemTitle).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }.padding(.horizontal, 16).padding(.vertical, 14)
            List(selection: $selection) {
                Section(String(localized: "navigation.general", defaultValue: "General", table: "Navigation")) {
                    entries([.overview, .proxies])
                }
                Section("管理") { entries([.subscriptions, .rules, .dns]) }
                Section(String(localized: "监测", table: "Navigation")) { entries([.connections, .logs]) }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 32)
            if let status = updates.status {
                VStack(alignment: .leading, spacing: 6) {
                    switch updates.phase {
                    case .ready, .failed:
                        Button(status) { updates.activate() }.buttonStyle(.waylineSecondary)
                    case .downloading(let percent):
                        HStack {
                            Text(status).monospacedDigit()
                            Spacer(minLength: 0)
                            Button { updates.cancel() } label: {
                                Image(systemName: "xmark.circle")
                            }.buttonStyle(.plain).accessibilityLabel(String(localized: "取消"))
                        }
                        ProgressView(value: percent.map(Double.init), total: 100).progressViewStyle(.linear)
                    default:
                        Text(status)
                        ProgressView().progressViewStyle(.linear)
                    }
                }.font(theme.fonts.compactBody).padding(.horizontal, 15).padding(.vertical, 10)
            }
            Divider().padding(.horizontal, 15)
            Button { selection = .settings } label: {
                navigationLabel(.settings)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                    .background(.tint.opacity(selection == .settings ? 0.16 : 0), in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == .settings ? .isSelected : [])
            .padding(10)
        }
        .background { SidebarConfiguration().allowsHitTesting(false).accessibilityHidden(true) }
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 176, ideal: 192, max: 245)
    }

    private func navigationLabel(_ page: Destination) -> some View {
        Label {
            Text(page.localizedTitle).font(theme.fonts.navigation)
        } icon: {
            WaylineSymbolTile(symbol: page.icon, color: page.sidebarColor)
        }
    }

    private func entries(_ destinations: [Destination]) -> some View {
        ForEach(destinations) { page in
            // The native highlight moves on mouse-down, before the binding changes.
            navigationLabel(page)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 5)
                .waylineScrollContent()
                .tag(page)
        }
    }
}

private struct SidebarConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = nil
            guard window != nil, let sidebar else { return }
            // SwiftUI can re-enable divider collapse after the split view is attached.
            observation = sidebar.observe(\.canCollapse, options: [.initial, .new]) { item, change in
                if change.newValue == true { item.canCollapse = false }
            }
        }

        private var sidebar: NSSplitViewItem? {
            var responder = nextResponder
            while let current = responder {
                if let split = current as? NSSplitViewController {
                    return split.splitViewItems.first { $0.behavior == .sidebar }
                }
                responder = current.nextResponder
            }
            return nil
        }
    }
}
