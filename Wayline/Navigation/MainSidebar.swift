import SwiftUI

enum Destination: String, CaseIterable, Identifiable {
    case overview = "概览", proxies = "代理"
    case subscriptions = "配置来源", rules = "分流规则", dns = "DNS"
    case connections = "连接", analysis = "网络分析", logs = "日志"
    case settings = "设置"

    var id: Self { self }
    var localizedTitle: String {
        switch self {
        case .analysis: analysisText(rawValue)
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
        case .analysis: "chart.bar.xaxis"
        case .logs: "doc.text"
        case .subscriptions: "tray.full"
        case .dns: "globe"
        case .rules: "slider.horizontal.3"
        case .settings: "gearshape"
        }
    }

    var sidebarColor: Color {
        switch self {
        case .overview: .blue
        case .proxies: .indigo
        case .subscriptions: .orange
        case .rules: .purple
        case .dns: .cyan
        case .connections: .green
        case .analysis: .indigo
        case .logs: Color.blue.mix(with: .gray, by: 0.6)
        case .settings: .gray
        }
    }
}

struct MainSidebar: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    let search: GlobalSearch
    private var updates: SoftwareUpdate { session.softwareUpdate }
    @Binding var selection: Destination
    let open: (SearchResult) -> Void

    var body: some View {
        let rows = search.searching ? SearchResult.results(search.query, session: session) : []
        VStack(spacing: 0) {
            GlobalSearchField(search: search, rows: rows, open: open)
            if search.searching {
                GlobalSearchResults(search: search, rows: rows, open: open)
            } else {
                navigation
            }
            if !search.searching || updates.status != nil { settings }
        }
        .background { SidebarConfiguration().allowsHitTesting(false).accessibilityHidden(true) }
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 176, ideal: 192, max: 245)
    }

    @ViewBuilder private var navigation: some View {
        List(selection: $selection) {
            Section(String(localized: "navigation.general", defaultValue: "General", table: "Navigation")) {
                entries([.overview, .proxies])
            }
            Section("管理") { entries([.subscriptions, .rules, .dns]) }
            Section(String(localized: "监测", table: "Navigation")) { entries([.connections, .analysis, .logs]) }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 32)
    }

    @ViewBuilder private var settings: some View {
        Divider().padding(.horizontal, 15)
        HStack(spacing: 0) {
            Button {
                if search.searching { search.query = "" }
                selection = .settings
            } label: {
                navigationLabel(.settings)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == .settings ? .isSelected : [])
            if let status = updates.status {
                SidebarUpdateButton(updates: updates, status: status)
            }
        }
        .background(.tint.opacity(selection == .settings ? 0.16 : 0), in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
        .padding(10)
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

private struct SidebarUpdateButton: View {
    let updates: SoftwareUpdate
    let status: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showCancel = false

    private var downloading: Bool {
        if case .downloading = updates.phase { return true }
        return false
    }

    var body: some View {
        let label = downloading ? String(localized: "取消下载", table: "Settings") : status
        Button {
            if downloading { updates.cancel() } else { updates.activate() }
        } label: {
            ZStack { icon }
                .frame(width: 22, height: 22)
                .foregroundStyle(.blue)
                .font(.system(size: 12, weight: .semibold))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: updates.showsInstallAction)
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!updates.canCheck && !downloading)
        .onHover { showCancel = $0 && downloading }
        .onChange(of: downloading) { showCancel = false }
        .accessibilityLabel(label)
        .accessibilityValue(downloading ? status : "")
        .help(downloading ? status + "\n" + label : status)
    }

    @ViewBuilder private var icon: some View {
        if updates.checking {
            ProgressView().controlSize(.small)
        } else if updates.showsInstallAction {
            Circle().fill(.blue)
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.white)
                .transition(.scale.combined(with: .opacity))
        } else {
            switch updates.phase {
            case .idle, .ready:
                Circle().strokeBorder(lineWidth: 1.25)
                Image(systemName: "arrow.down.to.line")
            case .downloading(let percent):
                if let percent {
                    let stroke: CGFloat = 1.75
                    Circle().strokeBorder(.secondary.opacity(0.2), lineWidth: stroke)
                    Circle().inset(by: stroke / 2).trim(from: 0, to: CGFloat(percent) / 100)
                        .stroke(style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .linear(duration: 0.15), value: percent)
                    if !showCancel {
                        Text(verbatim: "\(percent)%")
                            .font(.system(size: 8, weight: .semibold).monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 2.5)
                    }
                } else if !showCancel {
                    ProgressView().controlSize(.small)
                }
                if showCancel { Image(systemName: "xmark").font(.caption.bold()) }
            case .verifying, .installing:
                ProgressView().controlSize(.small)
            case .failed:
                Image(systemName: "arrow.clockwise.circle").resizable().foregroundStyle(.orange)
            }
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
