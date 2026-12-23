import SwiftUI
import WaylineApplication
import WaylineDomain

struct BypassCard: View {
    @Environment(\.wayline) private var theme
    @Bindable var editor: CaptureEditor
    @ViewState private var expanded = false

    private func option(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        WaylineSettingsRow(title: title, detail: detail) {
            Toggle(title, isOn: value).waylineSwitch().accessibilityHint(Text(detail))
        }
    }

    var body: some View {
        WaylineSettingsSection("代理绕过列表", symbol: "arrow.triangle.branch", actions: {
            Button { expanded = true } label: {
                Label(String(localized: "放大编辑", table: "Settings"), systemImage: "arrow.up.left.and.arrow.down.right")
            }.buttonStyle(.waylineSecondary).controlSize(.small)
        }) {
            VStack(alignment: .leading, spacing: 5) {
                Text("**系统代理**　匹配的连接沿用 macOS 原有路径。若未从其他入口进入 Wayline，就不会执行个人规则。", tableName: "Settings")
                Text("**TUN**　进入 TUN 后，先匹配个人规则。若未命中，下方匹配的目标由内核直连（DIRECT），其余按默认代理模式处理。", tableName: "Settings")
                Text("直接使用 HTTP、SOCKS5 或 Mixed 端口的连接不受这些偏好影响。", tableName: "Settings")
            }
            .font(theme.fonts.compactBody).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, theme.metrics.medium)
            Divider()
            option(String(localized: "绕过局域网", table: "Settings"), String(localized: "适用于当前局域网的打印机、NAS 等设备，不包括所有私有地址。", table: "Settings"), $editor.bypassLAN).setting(.bypassLAN)
            option(String(localized: "忽略简单主机名", table: "Settings"), String(localized: "适用于 printer 等不含点的主机名。", table: "Settings"), $editor.excludeSimpleHostnames).setting(.simple)
            Divider()
            WaylineFormField(title: String(localized: "自定义绕过地址", table: "Settings")) {
                BypassField(text: $editor.text, savedList: editor.savedList, height: 124).setting(.bypass)
            }.padding(.top, theme.metrics.medium)
            InlineCheck(.excludedBypass, page: .capture, link: .tun)
        }
        .sheet(isPresented: $expanded) {
            ExpandedBypass(text: editor.text, savedList: editor.savedList) { editor.text = $0 }
        }
    }
}

private struct BypassField: View {
    @Environment(\.wayline) private var theme
    @Binding var text: String
    private static let defaults = BypassSettings().bypassList.joined(separator: "\n")
    let savedList: String
    var expanded = false
    let height: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            CaptureAddressEditor(text: $text, field: .bypass, title: String(localized: "自定义绕过地址", table: "Settings"))
                .frame(height: height)
                .accessibilityHint(String(localized: "用作系统代理例外和 TUN 个人规则之后的直连偏好。", table: "Settings"))
            HStack {
                Text("支持域名、通配符（*.local）、IP 和 CIDR 网段。用换行、逗号或分号分隔。", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                SettingsDefaultsButton(
                    field: .listDefaults, isDefault: text == Self.defaults,
                    detail: String(localized: "仅恢复共用列表中的地址。局域网和简单主机名开关、TUN 接管网段保持不变。", table: "Settings"),
                    overwrite: text != savedList ? String(localized: "列表中尚未保存的修改将被覆盖。", table: "Settings") : nil,
                    expandedList: expanded
                ) { text = Self.defaults }
            }
        }
    }
}

private struct ExpandedBypass: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dialogHeight) private var available
    @ViewState var text: String
    let savedList: String
    let apply: (String) -> Void

    private var issue: String? {
        do { _ = try BypassSettings.parse(text); return nil }
        catch { return error.localizedDescription }
    }

    var body: some View {
        FrostDialog(size: .editor, title: String(localized: "编辑代理绕过列表", table: "Settings"),
                    subtitle: String(localized: "系统代理用作例外，TUN 在个人规则之后按列表直连。完成后请在网络接管页面保存。", table: "Settings"),
                    symbol: "arrow.triangle.branch", error: issue, enabled: issue == nil,
                    shortcut: .save, cancel: { dismiss() }, primary: String(localized: "完成"), submit: {
                        apply(text)
                        dismiss()
                    }) {
            BypassField(text: $text, savedList: savedList, expanded: true, height: min(420, max(230, available - 290)))
        }
    }
}
