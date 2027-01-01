import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionForm: View {
    let store: SubscriptionStore
    let importFile: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Bool
    @ViewState private var address = ""
    @ViewState private var name = ""
    @ViewState private var expanded = false
    @ViewState private var automatic = true
    @ViewState private var hours = 12

    private var url: URL? { subscriptionURL(address) }

    var body: some View {
        FrostDialog(size: .standard, title: String(localized: "添加订阅", table: "Subscriptions"),
                    subtitle: String(localized: "粘贴服务商提供的链接，自动获取并更新配置。", table: "Subscriptions"),
                    symbol: "link", icon: AnyView(RoutingGlyph.subscription.image), headerAccessory: AnyView(
                        Button(action: importFile) {
                            Label(String(localized: "导入本地文件…", table: "Subscriptions"), systemImage: "folder")
                        }
                            .buttonStyle(.waylineGhost)
                    ), error: store.errorMessage, enabled: url != nil,
                    cancel: { dismiss() }, primary: String(localized: "添加订阅", table: "Subscriptions"), submit: submit) {
            DialogSection {
                SubscriptionAddressField(address: $address, focus: $focus)
            }
            WaylineDisclosure(title: String(localized: "更多设置", table: "Subscriptions"), expanded: $expanded)
            if expanded {
                DialogSection {
                    DialogField(title: String(localized: "订阅名称（可选）", table: "Subscriptions"), text: $name, prompt: String(localized: "默认使用服务商名称或域名", table: "Subscriptions"))
                    VStack(spacing: 0) {
                        WaylineSettingsRow(title: String(localized: "自动更新"), symbol: "arrow.triangle.2.circlepath") {
                            Toggle("自动更新", isOn: $automatic).waylineSwitch()
                        }
                        Divider()
                        WaylineSettingsRow(title: String(localized: "更新间隔"), symbol: "clock", width: .short) {
                            IntervalPicker(hours: $hours)
                        }.disabled(!automatic).opacity(automatic ? 1 : 0.55)
                    }
                }
            }
        }
        .onAppear { focus = true }
        .onDisappear { store.errorMessage = nil }
    }

    private func submit() {
        guard let url else { return }
        if store.addSource(url, name: name, automatic: automatic, hours: hours) { dismiss() }
    }
}

struct SubscriptionAddressField: View {
    @Binding var address: String
    @FocusState.Binding var focus: Bool
    var editableCopy = false

    var body: some View {
        let url = subscriptionURL(address)
        WaylineFormField(title: String(localized: "订阅地址", table: "Subscriptions")) {
            WaylineField(symbol: "link", focused: focus,
                         issue: (editableCopy || !address.isEmpty) && url == nil ? String(localized: "请输入有效的 HTTP 或 HTTPS 订阅链接。", table: "Subscriptions") : nil) {
                let prompt = String(localized: "粘贴订阅链接", table: "Subscriptions")
                TextField(prompt, text: $address).focused($focus)
                    .accessibilityLabel(String(localized: "订阅地址", table: "Subscriptions"))
                if editableCopy {
                    WaylineCopyButton(title: String(localized: "复制")) { address }
                        .buttonStyle(.waylineIcon).controlSize(.small)
                }
                PasteSubscriptionLink(text: $address) { focus = true }
            }
        }
        Label(String(localized: "订阅地址可能包含访问凭据，请勿分享。", table: "Subscriptions"), systemImage: "lock")
            .font(.caption).foregroundStyle(.secondary)
        if url?.scheme?.lowercased() == "http" {
            WaylineNotice(String(localized: "HTTP 会明文传输链接和配置，建议使用 HTTPS。", table: "Subscriptions"))
        }
    }
}

struct PasteSubscriptionLink: View {
    @Binding var text: String
    let focus: () -> Void
    @Environment(\.waylineNotify) private var notify

    var body: some View {
        Button {
            focus()
            guard let value = NSPasteboard.general.string(forType: .string),
                  subscriptionURL(value) != nil else {
                notify(String(localized: "剪贴板中没有有效的订阅链接。", table: "Subscriptions"), .warning)
                return
            }
            text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } label: {
            Image(systemName: "clipboard")
        }
        .buttonStyle(.waylineIcon).controlSize(.small)
        .accessibilityLabel(String(localized: "粘贴订阅链接", table: "Subscriptions")).help(String(localized: "从剪贴板粘贴订阅链接", table: "Subscriptions"))
    }
}
