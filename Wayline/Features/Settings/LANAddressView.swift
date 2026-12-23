import SwiftUI
import WaylineApplication
import WaylineDomain

struct LANAddressView: View {
    @Environment(\.wayline) private var theme
    @Environment(\.scenePhase) private var phase
    let networks: LANNetworks
    let editor: ProxyEditor
    let report: PortReport?
    @ViewState private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WaylineSettingsRow(title: String(localized: "当前网络", table: "Settings"), width: .flexible) {
                Spacer(minLength: 0)
                if let current = networks.selected {
                    if networks.addresses.count > 1 {
                        WaylinePicker(title: String(localized: "展示地址的网络", table: "Settings"), selection: Binding(get: { current.id }, set: { id in
                            if let item = networks.addresses.first(where: { $0.id == id }) {
                                networks.select(item)
                            }
                        }), choices: networks.addresses.map { ($0.id, "\($0.label)  ·  \($0.ip)") }, style: .compact)
                            .frame(maxWidth: 330)
                    } else {
                        Text(current.label).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                }
                Button(String(localized: "刷新局域网地址", table: "Settings"), systemImage: "arrow.clockwise") { refresh += 1 }
                    .buttonStyle(.waylineIcon).controlSize(.small).help(String(localized: "刷新局域网地址", table: "Settings"))
            }
            if let current = networks.selected {
                if networks.addresses.count > 1 {
                    note(String(localized: "仅切换展示和复制的地址，不限制代理监听的网卡。", table: "Settings"))
                }
                if let change = networks.change {
                    note(change == .network ? String(localized: "当前网络已切换，请检查其他设备的代理设置。", table: "Settings") :
                        String(localized: "局域网地址已更新，请检查其他设备的代理设置。", table: "Settings"))
                }
                row(String(localized: "本机 IP", table: "Settings"), current.ip)
                let proxy = try? editor.candidate()
                ForEach(ProxySettings.Service.allCases, id: \.self) { service in
                    let kind = proxy?.listener(for: service)?.kind
                    row(service.localizedTitle, proxy?.lanAddress(for: service, on: current),
                        status: kind.flatMap { report?.results[$0] })
                }
                if editor.sharingChanged {
                    note(String(localized: "当前展示的是草稿，局域网或认证设置尚未保存。", table: "Settings"))
                }
                note(String(localized: "其他设备需与此 Mac 网络互通。", table: "Settings") + SimulationNotice.address)
            } else {
                switch networks.status {
                case .loading: WaylineLoadingState(String(localized: "正在获取网络地址…", table: "Settings"), style: .local, delayed: true)
                case .ready: WaylineEmptyState(title: String(localized: "暂无可用的局域网地址", table: "Settings"), detail: String(localized: "请连接 Wi-Fi 或有线网络后重试。", table: "Settings"), size: .compact).padding(.vertical, theme.metrics.small)
                case .failed: WaylineNotice(String(localized: "无法读取网络地址，请点击刷新重试。", table: "Settings"), kind: .error, inline: true)
                }
            }
        }
        .task(id: refresh) { await networks.observe() }
        .onChange(of: phase) { _, value in if value == .active { refresh += 1 } }
        .task(id: networks.change) {
            guard networks.change != nil else { return }
            do {
                try await Task.sleep(for: .seconds(5))
                networks.clearChange()
            } catch {}
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(theme.fonts.compactBody).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, theme.metrics.settingDetailGap)
    }

    private func row(_ title: String, _ value: String?, status: PortAvailability? = nil) -> some View {
        let action = title == String(localized: "本机 IP", table: "Settings") ? String(localized: "复制本机 IP", table: "Settings") : String(localized: "复制局域网 \(title) 地址", table: "Settings")
        return WaylineSettingsRow(title: title) {
            if let status, status != .available {
                Label(status == .unknown ? String(localized: "检测失败") : status.title, systemImage: "exclamationmark.triangle")
                    .font(theme.fonts.settingStatus).foregroundStyle(theme.colors.warning)
                    .help((report?.checkTimeDescription ?? "") + String(localized: "\n端口未通过检测，其他设备可能连接到其他服务。", table: "Settings"))
            }
            Text(value ?? (editor.problem == nil ? String(localized: "未开启") : String(localized: "待校验", table: "Settings")))
                .monospacedDigit().textSelection(.enabled)
            WaylineCopyButton(title: action) { value }
                .buttonStyle(.waylineIcon).controlSize(.small).disabled(value == nil).help(action)
        }
    }
}
