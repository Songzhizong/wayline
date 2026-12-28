import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionReminderDialog: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(OverviewModel.self) private var model
    let store: SubscriptionStore
    let item: Subscription
    @ViewState private var automatic: Bool
    @ViewState private var hours: Int
    @ViewState private var usage: Bool
    @ViewState private var percent: Int
    @ViewState private var expiry: Bool
    @ViewState private var days: Int
    @ViewState private var error: String?
    @ViewState private var saving = false

    init(store: SubscriptionStore, item: Subscription) {
        self.store = store
        self.item = item
        _automatic = State(initialValue: item.automatic)
        _hours = State(initialValue: item.hours)
        _usage = State(initialValue: item.reminders?.usagePercent != nil)
        _percent = State(initialValue: item.reminders?.usagePercent ?? 90)
        _expiry = State(initialValue: item.reminders?.daysBeforeExpiry != nil)
        _days = State(initialValue: item.reminders?.daysBeforeExpiry ?? 7)
    }

    var body: some View {
        FrostDialog(size: .standard, title: String(localized: "自动更新与提醒", table: "Subscriptions"),
                    subtitle: item.name, symbol: "bell", error: error, busy: saving,
                    cancel: { dismiss() }, primary: String(localized: "保存"), submit: save) {
            Text("更新设置", tableName: "Subscriptions").font(theme.fonts.cardTitle)
            WaylineCard {
                HStack {
                    Toggle("自动更新", isOn: $automatic).toggleStyle(.checkbox).font(theme.fonts.label)
                    Spacer()
                    Text("更新间隔").foregroundStyle(theme.colors.muted)
                    IntervalPicker(hours: $hours).frame(width: 175).disabled(!automatic)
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
                try store.setReminders(for: item, automatic: automatic, hours: hours,
                                       usagePercent: usage ? percent : nil, daysBeforeExpiry: expiry ? days : nil)
                dismiss()
            } catch { self.error = sourceMessage(error) }
        }
    }
}
