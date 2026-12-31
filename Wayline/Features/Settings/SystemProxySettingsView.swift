import SwiftUI
import WaylineApplication
import WaylineDomain

struct SystemProxySettingsView: View {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    @Bindable var editor: SystemProxyEditor
    let installation: AppInstallation?
    let openPorts: () -> Void
    @ViewState private var expanded = false

    var body: some View {
        Group {
            protocols.checkPorts(ListenerPorts(editor.store.settings.proxy), store: editor.store)
            services
            changes
        }
        .onChange(of: location, initial: true) { _, target in
            if let target, [.system, .systemHTTP, .systemHTTPS, .systemSocks].contains(target.field) { expanded = true }
        }
        .onAppear {
            if editor.draft.issue(ports: editor.store.settings.proxy) != nil { expanded = true }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(theme.fonts.compactBody).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var protocols: some View {
        let ports = editor.store.settings.proxy
        return WaylineSettingsSection("代理协议", icon: SettingsIcon.network, spacing: theme.metrics.small, actions: {
            Button("管理本地代理", action: openPorts).buttonStyle(.waylineSecondary).controlSize(.regular)
        }) {
            let web = editor.draft.http || editor.draft.https
            if web || editor.draft.socks {
                let same = web && editor.draft.socks && ports.httpAddress == ports.socksAddress
                if web {
                    let protocols = [editor.draft.http ? "HTTP" : nil, editor.draft.https ? "HTTPS" : nil,
                                     same ? "SOCKS5" : nil].compactMap { $0 }.joined(separator: " / ")
                    WaylineInfoRow(protocols, value: ports.httpAddress ?? String(localized: "端口未开启", table: "Settings"))
                }
                if editor.draft.socks && !same {
                    WaylineInfoRow("SOCKS5", value: ports.socksAddress ?? String(localized: "端口未开启", table: "Settings"))
                }
            }
            if let report = editor.store.latestPorts(for: ListenerPorts(ports)), !report.issues.isEmpty {
                Label(report.issues.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.warning)
                    .help(report.checkTimeDescription)
                note(String(localized: "启动前会检查全部已启用端口。独立端口冲突时不会改用混合端口。", table: "Settings"))
            }
            Divider()
            DisclosureGroup(String(localized: "高级协议设置", table: "Settings"), isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 0) {
                    proxy("HTTP", ports.httpAddress, $editor.draft.http).setting(.systemHTTP)
                    proxy("HTTPS", ports.httpAddress, $editor.draft.https).setting(.systemHTTPS)
                    proxy("SOCKS5", ports.socksAddress, $editor.draft.socks).setting(.systemSocks)
                    note(String(localized: "选择 macOS 使用的代理协议。地址取自已保存的本地代理，优先使用独立端口。", table: "Settings"))
                }.padding(.horizontal, 6).padding(.bottom, 5)
            }.disclosureGroupStyle(WaylineDisclosureStyle()).setting(.system)
            note(String(localized: "接管期间保存后会重新核验并应用。已有手动代理、PAC 或自动发现时会暂停接管。", table: "Settings"))
            InlineCheck(.protocols, page: .capture)
            InlineCheck(.listeners, page: .capture, link: .ports)
        }
    }

    private func proxy(_ title: String, _ address: String?, _ enabled: Binding<Bool>) -> some View {
        WaylineSettingsRow(title: title) {
            Text(address ?? String(localized: "端口未开启", table: "Settings")).monospacedDigit().font(theme.fonts.settingStatus)
                .foregroundStyle(address == nil && enabled.wrappedValue ? theme.colors.warning : theme.colors.muted)
            Toggle(title + String(localized: " 代理", table: "Settings"), isOn: enabled).waylineSwitch()
        }
    }

    private var services: some View {
        WaylineSettingsSection("网络服务", icon: SettingsIcon.localNetwork, spacing: theme.metrics.small, actions: {
            WaylineSegments(title: String(localized: "网络服务"), values: [true, false], selection: $editor.draft.automatic) {
                $0 ? String(localized: "自动选择") : String(localized: "手动选择")
            }.frame(width: theme.metrics.standardControlWidth).setting(.services)
        }) {
            if editor.draft.automatic {
                note(String(localized: "跟随当前默认网络服务，切换 Wi-Fi 或以太网时自动选择。", table: "Settings"))
            } else {
                HStack {
                    note(editor.serviceIDs == nil ? String(localized: "无法读取网络服务，请刷新后重试。", table: "Settings") : editor.services.isEmpty ? String(localized: "没有可用的网络服务，请刷新或改用自动选择。", table: "Settings") : String(localized: "可多选，请包含当前默认物理网络服务。", table: "Settings"))
                    Spacer()
                    Button("刷新", systemImage: "arrow.clockwise") { editor.refresh() }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }.setting(.manual)
                ForEach(editor.services) { service in
                    Toggle(service.name, isOn: Binding(
                        get: { editor.draft.serviceIDs.contains(service.id) },
                        set: { selected in
                            editor.draft.serviceIDs.removeAll { $0 == service.id }
                            if selected { editor.draft.serviceIDs.append(service.id) }
                        }
                    )).waylineCheckbox()
                        .waylineListRow(.compact)
                }
                if !editor.missing.isEmpty {
                    HStack {
                        InlineCheck(.services, page: .capture)
                        Spacer()
                        Button(String(localized: "移除不可用项", table: "Settings")) {
                            let missing = editor.missing
                            editor.draft.serviceIDs.removeAll { missing.contains($0) }
                        }.buttonStyle(.waylineSecondary).controlSize(.small)
                    }
                }
            }
        }
    }

    private var changes: some View {
        WaylineSettingsSection(String(localized: "网络变化", table: "Settings"), icon: SettingsIcon.networkChange) {
            WaylineSettingsRow(title: String(localized: "系统代理被其他应用修改时", table: "Settings"), width: .standard) {
                WaylinePicker(title: String(localized: "冲突处理", table: "Settings"), selection: $editor.draft.conflictPolicy,
                              choices: [(.resume, String(localized: "释放后自动恢复", table: "Settings")),
                                        (.maintain, String(localized: "始终保持接管", table: "Settings")),
                                        (.relinquish, String(localized: "停止接管", table: "Settings"))], style: .compact)
            }.setting(.conflict)
            switch editor.draft.conflictPolicy {
            case .resume:
                note(String(localized: "系统代理释放后自动恢复。在 Wayline 中关闭系统代理可取消等待。", table: "Settings"))
            case .maintain:
                note(String(localized: "尝试替换可核验的本机代理。持续冲突或无法替换时等待释放。", table: "Settings"))
            case .relinquish:
                note(String(localized: "保留外部修改，直到你再次开启系统代理。", table: "Settings"))
            }
            if let installation {
                WaylineSettingsRow(title: String(localized: "代理出现故障时通知我", table: "Settings")) {
                    NetworkAlertsToggle(installation: installation)
                }
            }
        }
    }
}
