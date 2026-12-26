import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionEditDraft: Identifiable {
    let item: Subscription
    let address: URL
    var id: UUID { item.id }
}

struct SubscriptionForm: View {
    let original: SubscriptionEditDraft?

    let store: SubscriptionStore
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Bool
    @ViewState private var address = ""
    @ViewState private var name = ""
    @ViewState private var expanded = false
    @ViewState private var automatic = true
    @ViewState private var hours = 12

    init(store: SubscriptionStore, original: SubscriptionEditDraft? = nil) {
        self.store = store
        self.original = original
        _address = State(initialValue: original?.address.absoluteString ?? "")
        _name = State(initialValue: original?.item.name ?? "")
        _automatic = State(initialValue: original?.item.automatic ?? true)
        _hours = State(initialValue: original?.item.hours ?? 12)
        _expanded = State(initialValue: original != nil)
    }

    private var url: URL? { subscriptionURL(address) }

    var body: some View {
        FrostDialog(size: .standard, title: original == nil ? String(localized: "添加订阅", table: "Subscriptions") : String(localized: "编辑订阅", table: "Subscriptions"), subtitle: original != nil ? "" : String(localized: "粘贴服务商提供的链接，自动获取并更新配置。", table: "Subscriptions"),
                    symbol: "link", error: store.errorMessage, enabled: url != nil && !(original.map { store.busy.contains($0.id) } ?? false),
                    cancel: { dismiss() }, primary: original == nil ? String(localized: "添加订阅", table: "Subscriptions") : String(localized: "保存"), submit: submit) {
            DialogSection {
                WaylineFormField(title: String(localized: "订阅地址", table: "Subscriptions")) {
                    WaylineField(symbol: "link", focused: focus, invalid: !address.isEmpty && url == nil) {
                        TextField(String(localized: "粘贴订阅链接", table: "Subscriptions"), text: $address).focused($focus).accessibilityLabel(String(localized: "订阅地址", table: "Subscriptions"))
                        if original != nil {
                            WaylineCopyButton(title: String(localized: "复制")) { address }
                                .buttonStyle(.waylineIcon).controlSize(.small)
                        }
                        PasteSubscriptionLink(text: $address) { focus = true }
                    }
                }
                if !address.isEmpty && url == nil {
                    WaylineNotice(String(localized: "请输入有效的 HTTP 或 HTTPS 订阅链接。", table: "Subscriptions"), kind: .error)
                } else if url?.scheme?.lowercased() == "http" {
                    WaylineNotice(String(localized: "HTTP 会明文传输链接和配置，建议使用 HTTPS。", table: "Subscriptions"))
                }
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
                        if let next = original?.item.nextUpdate, automatic, hours == original?.item.hours {
                            Divider()
                            WaylineInfoRow(String(localized: "下次更新", table: "Subscriptions"), value: subscriptionTime(next))
                                .padding(.vertical, 8)
                        }
                    }
                }
            }
        }
        .onAppear { focus = true }
        .onDisappear { store.errorMessage = nil }
    }

    private func submit() {
        guard let url else { return }
        if let original {
            if store.updateSubscription(original.item, url: url, previous: original.address,
                                        name: name, automatic: automatic, hours: hours) { dismiss() }
            return
        }
        if store.addSource(url, name: name, automatic: automatic, hours: hours) { dismiss() }
    }
}

struct PasteSubscriptionLink: View {
    @Binding var text: String
    let focus: () -> Void
    @ViewState private var unavailable = false

    var body: some View {
        Button {
            focus()
            guard let value = NSPasteboard.general.string(forType: .string),
                  subscriptionURL(value) != nil else {
                unavailable = true
                return
            }
            text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } label: {
            Image(systemName: "clipboard")
        }
        .buttonStyle(.waylineIcon).controlSize(.small)
        .accessibilityLabel(String(localized: "粘贴订阅链接", table: "Subscriptions")).help(String(localized: "从剪贴板粘贴订阅链接", table: "Subscriptions"))
        .popover(isPresented: $unavailable) {
            WaylineNotice(String(localized: "剪贴板中没有有效的订阅链接。", table: "Subscriptions")).padding(8)
        }
    }
}
