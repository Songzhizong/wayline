import SwiftUI
import WaylineApplication
import WaylineDomain

struct TUNSettingsView: View {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    @Environment(SettingsFeedback.self) private var feedback
    @Bindable var editor: TUNEditor
    @ViewState private var advanced = false
    var body: some View {
        Group {
            routing
            resolution
            advancedOptions
        }.onChange(of: location, initial: true) { _, target in
            if let target, [.stack, .mtu, .device, .strict, .included, .excluded].contains(target.field) {
                advanced = true
            }
        }.onAppear { if editor.issue != nil { advanced = true } }
    }

    private func heading(_ title: String, _ icon: String) -> some View {
        WaylineCardHeader(title, symbol: icon)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(theme.fonts.compactBody).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var routing: some View {
        WaylineSettingsSection(String(localized: "路由与网卡", table: "Settings"), symbol: "arrow.triangle.branch") {
            WaylineSettingsRow(title: String(localized: "自动配置路由", table: "Settings"), detail: editor.draft.autoRoute
                ? String(localized: "在高级设置中指定哪些网段进入 TUN。", table: "Settings")
                : String(localized: "关闭后仍可编辑网段，包含、排除和严格路由设置仅在开启自动路由时使用。", table: "Settings")) {
                Toggle(String(localized: "自动配置路由", table: "Settings"), isOn: $editor.draft.autoRoute).waylineSwitch()
            }.setting(.autoRoute)
            WaylineSettingsRow(title: String(localized: "自动检测出口网卡", table: "Settings")) { Toggle(String(localized: "自动检测出口网卡", table: "Settings"), isOn: $editor.draft.autoDetectInterface).waylineSwitch() }.setting(.detect)
            note(String(localized: "基础 TUN 默认接管 IPv4 和 IPv6。关闭内核 IPv6 后，IPv6 流量不经过 TUN。其他 VPN 的更具体路由可能优先。运行时临时登记系统 DNS，不改写网络服务中保存的 DNS 设置。进入 TUN 的 53 端口查询使用会话 DNS，常用网页端口启用域名嗅探。", table: "Settings"))
            InlineCheck(.detection, page: .capture, link: .interface)
            InlineCheck(.routes, page: .capture, link: .tun)
        }
    }

    private var resolution: some View {
        WaylineSettingsSection(String(localized: "DNS 与 IPv6", table: "Settings"), symbol: "network") {
            WaylineSettingsRow(title: String(localized: "DNS 劫持", table: "Settings"), width: .standard) {
                WaylinePicker(title: String(localized: "DNS 劫持", table: "Settings"), selection: $editor.draft.dnsHijack,
                              choices: [(.automatic, String(localized: "跟随 DNS 设置", table: "Settings")), (.disabled, String(localized: "关闭")),
                                        (.udp, String(localized: "仅 UDP 53", table: "Settings")), (.tcpAndUDP, String(localized: "TCP 与 UDP 53", table: "Settings"))], style: .compact)
            }.setting(.dns)
            WaylineSettingsRow(title: String(localized: "IPv6 接管", table: "Settings"), width: .standard) {
                WaylinePicker(title: String(localized: "IPv6 接管", table: "Settings"), selection: $editor.draft.ipv6,
                              choices: [(.inherit, String(localized: "跟随内核设置")), (.enabled, String(localized: "开启")), (.disabled, String(localized: "关闭"))], style: .compact)
            }.setting(.ipv6)
            if editor.draft.ipv6 == .inherit {
                note(editor.store.settings.kernel.ipv6 ? String(localized: "跟随已保存的内核设置，IPv6 接管为开启。", table: "Settings") : String(localized: "跟随已保存的内核设置，IPv6 接管为关闭。", table: "Settings"))
            }
            InlineCheck(.ipv6, page: .capture, link: .connection)
            InlineCheck(.ranges, page: .capture, link: .tun)
        }
    }

    private func networkField(_ title: String, _ placeholder: String, _ detail: String, _ text: Binding<String>, field: SettingID) -> some View {
        WaylineFormField(title: title, help: detail) {
            CaptureAddressEditor(text: text, field: field, title: title, placeholder: placeholder)
                .frame(height: 92).accessibilityHint(Text(detail + placeholder))
        }
    }

    private var advancedOptions: some View {
        WaylineCard {
            DisclosureGroup(isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                    WaylineSettingsRow(title: String(localized: "协议栈", table: "Settings"), width: .standard) {
                        WaylinePicker(title: String(localized: "协议栈", table: "Settings"), selection: $editor.draft.stack,
                                      choices: [(.automatic, String(localized: "内核默认")), (.system, "System"),
                                                (.gvisor, "gVisor"), (.mixed, "Mixed")], style: .compact)
                    }.setting(.stack)
                    WaylineSettingsRow(title: String(localized: "MTU（字节）", table: "Settings")) {
                        WaylineTextField(title: "MTU", text: $editor.mtu, kind: .number, size: .compact,
                                         invalid: feedback.presentation.failure(for: .capture)?.field == .mtu)
                            .frame(width: theme.metrics.shortNumberWidth)
                    }.setting(.mtu)
                    WaylineSettingsRow(title: String(localized: "虚拟接口名称", table: "Settings"), width: .standard) {
                        WaylineTextField(title: String(localized: "虚拟接口名称", table: "Settings"), text: $editor.draft.device, prompt: String(localized: "自动分配", table: "Settings"),
                                         size: .compact, invalid: feedback.presentation.failure(for: .capture)?.field == .device)
                    }.setting(.device)
                    WaylineSettingsRow(title: String(localized: "严格路由", table: "Settings")) { Toggle(String(localized: "严格路由", table: "Settings"), isOn: $editor.draft.strictRoute).waylineSwitch() }
                        .disabled(!editor.draft.autoRoute).setting(.strict)
                    note(String(localized: "MTU 范围为 1280–65535。接口名称留空自动分配，或填写 utun 加数字。", table: "Settings")).padding(.bottom, theme.metrics.small)
                    Divider()
                    note(String(localized: "以下网段仅用于自动路由。每行填写一个 IPv4 或 IPv6 网段，如 192.168.1.0/24 或 fd00::/8。", table: "Settings")).padding(.vertical, theme.metrics.medium)
                    networkField(String(localized: "包含接管网段"), String(localized: "留空使用默认路由范围", table: "Settings"),
                                 String(localized: "指定进入 TUN 的范围。进入后先匹配个人规则。", table: "Settings"), $editor.included, field: .included).setting(.included)
                    InlineCheck(.ranges, page: .capture, link: .ipv6)
                    networkField(String(localized: "排除接管网段"), String(localized: "留空不额外排除网段", table: "Settings"),
                                 String(localized: "排除的网段不进入 TUN，沿用原有路径（如 OpenVPN）。若未从其他入口进入 Wayline，就不会执行个人规则。", table: "Settings"), $editor.excluded, field: .excluded).padding(.top, theme.metrics.formRowGap).setting(.excluded)
                    InlineCheck(.excludedBypass, page: .capture, link: .bypass)
                }.padding(.horizontal, 6).padding(.bottom, 5)
            } label: {
                heading(String(localized: "高级设置"), "slider.horizontal.3")
            }.disclosureGroupStyle(WaylineDisclosureStyle())
        }
    }
}
