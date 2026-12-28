import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionReminderDialog: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(OverviewModel.self) private var model
    let store: SubscriptionStore
    let item: Subscription
    let previous: URL?
    @ViewState private var name: String
    @ViewState private var address: String
    @ViewState private var replacement: URL?
    @FocusState private var focused: Bool
    @ViewState private var automatic: Bool
    @ViewState private var hours: Int
    @ViewState private var usage: Bool
    @ViewState private var percent: Int
    @ViewState private var expiry: Bool
    @ViewState private var days: Int
    @ViewState private var error: String?
    @ViewState private var saving = false

    init(store: SubscriptionStore, item: Subscription, previous: URL? = nil) {
        self.previous = previous
        _name = State(initialValue: item.name)
        _address = State(initialValue: previous?.absoluteString ?? "")
        self.store = store
        self.item = item
        _automatic = State(initialValue: item.automatic)
        _hours = State(initialValue: item.hours)
        _usage = State(initialValue: item.reminders?.usagePercent != nil)
        _percent = State(initialValue: item.reminders?.usagePercent ?? 90)
        _expiry = State(initialValue: item.reminders?.daysBeforeExpiry != nil)
        _days = State(initialValue: item.reminders?.daysBeforeExpiry ?? 7)
    }

    private var url: URL? { subscriptionURL(address) }

    private func settings(_ previous: URL) -> SubscriptionSettings {
        var draft = SubscriptionSettings(item, previous: previous)
        draft.name = name
        draft.automatic = automatic
        draft.hours = hours
        draft.usagePercent = usage ? percent : nil
        draft.daysBeforeExpiry = expiry ? days : nil
        return draft
    }

    var body: some View {
        if let replacement, let previous {
            SubscriptionReplacementDialog(store: store, source: item, action: .address(replacement),
                                          settings: settings(previous), back: { self.replacement = nil })
        } else {
            form
        }
    }

    private var form: some View {
        let editing = previous != nil
        let title = editing ? String(localized: "订阅设置", table: "Subscriptions")
                            : String(localized: "自动更新与提醒", table: "Subscriptions")
        return FrostDialog(size: .standard, title: title, subtitle: item.name, symbol: editing ? "gearshape" : "bell",
                           error: error, busy: saving,
                           enabled: !editing || (url != nil && !store.busy.contains(item.id)),
                           cancel: { dismiss() },
                           primary: editing && url != previous ? String(localized: "下一步", table: "Subscriptions") : String(localized: "保存"),
                           submit: save) {
            if editing { sourceFields }
            Text("更新设置", tableName: "Subscriptions").font(theme.fonts.cardTitle)
            WaylineCard {
                HStack {
                    Toggle("自动更新", isOn: $automatic).toggleStyle(.checkbox).font(theme.fonts.label)
                    Spacer()
                    Text("更新间隔").foregroundStyle(theme.colors.muted)
                    IntervalPicker(hours: $hours).frame(width: 175).disabled(!automatic)
                }
                if editing, automatic, item.hours == hours, let next = item.nextUpdate {
                    WaylineInfoRow(String(localized: "下次更新", table: "Subscriptions"), value: subscriptionTime(next))
                }
            }
            Text("提醒设置", tableName: "Subscriptions").font(theme.fonts.cardTitle)
            WaylineCard {
                let quota = String(localized: "流量提醒", table: "Subscriptions")
                HStack {
                    Toggle(quota, isOn: $usage).toggleStyle(.checkbox).font(theme.fonts.label)
                    Spacer()
                    WaylinePicker(title: quota, selection: $percent, choices: [50, 70, 80, 85, 90, 95, 100].map {
                        ($0, String(localized: "已用 \($0)%", table: "Subscriptions"))
                    }).frame(width: 175).disabled(!usage)
                }
                theme.listDivider
                let expiration = String(localized: "到期提醒", table: "Subscriptions")
                HStack {
                    Toggle(expiration, isOn: $expiry).toggleStyle(.checkbox).font(theme.fonts.label)
                    Spacer()
                    WaylinePicker(title: expiration, selection: $days, choices: [1, 3, 5, 7, 14, 30].map {
                        ($0, String(localized: "到期前 \($0) 天", table: "Subscriptions"))
                    }).frame(width: 175).disabled(!expiry)
                }
            }
            Label(String(localized: "达到提醒条件时仅发送通知，不会自动切换订阅。", table: "Subscriptions"),
                  systemImage: "info.circle").foregroundStyle(theme.colors.muted)
            if (usage && item.usage?.remaining == nil) || (expiry && item.expiresAt == nil) {
                WaylineNotice(String(localized: "缺少用量或到期信息，收到对应数据后才能提醒。", table: "Subscriptions"), kind: .info)
            }
        }
    }

    private var sourceFields: some View {
        DialogSection {
            DialogField(title: String(localized: "订阅名称（可选）", table: "Subscriptions"), text: $name,
                        prompt: String(localized: "默认使用服务商名称或域名", table: "Subscriptions"))
            SubscriptionAddressField(address: $address, focus: $focused, editableCopy: true)
            if let url, url != previous {
                Text("格式正确，下一步下载并校验，确认后才会替换。", tableName: "Subscriptions")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            if (usage && item.reminders?.usagePercent != percent) || (expiry && item.reminders?.daysBeforeExpiry != days),
               let installation = model.installation, !(await installation.allowSubscriptionReminders()) {
                error = String(localized: "通知未获允许。可在系统设置的“通知”中为 Wayline 开启提醒。", table: "Settings")
                return
            }
            do {
                if let previous {
                    guard let url else { return }
                    if url != previous {
                        error = nil
                        replacement = url
                        return
                    }
                    try store.updateSettings(item, settings: settings(previous))
                } else {
                    try store.setReminders(for: item, automatic: automatic, hours: hours,
                                           usagePercent: usage ? percent : nil, daysBeforeExpiry: expiry ? days : nil)
                }
                dismiss()
            } catch { self.error = sourceMessage(error) }
        }
    }
}
