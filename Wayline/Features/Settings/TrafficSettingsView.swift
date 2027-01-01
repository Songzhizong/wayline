import SwiftUI
import WaylinePersistence

struct TrafficSettingsView: View {
    let monitor: TrafficMonitor
    @ViewState private var confirmation: Confirmation?
    private var prefs: TrafficPreferences { monitor.usage?.preferences ?? TrafficPreferences() }
    private enum Confirmation {
        case stop(TrafficPreferences)
        case shorten(TrafficPreferences)
        case clear(TrafficClear)

        var title: String {
            switch self {
            case .stop: String(localized: "关闭网络分析？", table: "Settings")
            case .shorten(let value) where value.days == 1: String(localized: "仅保留最近 1 天？", table: "Settings")
            case .shorten(let value): String(localized: "仅保留最近 \(value.days) 天？", table: "Settings")
            case .clear(.today): String(localized: "清除今天的统计？", table: "Settings")
            case .clear(.websites): String(localized: "清除网站访问明细？", table: "Settings")
            case .clear(.all): String(localized: "清除全部网络统计？", table: "Settings")
            }
        }

        var message: String {
            switch self {
            case .stop(let value):
                value.days == 1
                    ? String(localized: "网站明细也会停止记录。已有数据按 1 天保留期自动清理。", table: "Settings")
                    : String(localized: "网站明细也会停止记录。已有数据按 \(value.days) 天保留期自动清理。", table: "Settings")
            case .shorten:
                String(localized: "超出新保留期的统计和网站明细将立即删除，无法撤销。", table: "Settings")
            case .clear(.websites):
                String(localized: "删除所有目标域名和目标 IP，保留流量总量、来源（含局域网 IP）、服务和出口统计。此操作无法撤销。", table: "Settings")
            case .clear:
                String(localized: "所选范围内的统计和网站明细将永久删除。当前连接和记录开关不受影响。", table: "Settings")
            }
        }
    }

    private func update(_ key: WritableKeyPath<TrafficPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { prefs[keyPath: key] }, set: { flag in
            var value = prefs
            value[keyPath: key] = flag
            if !value.enabled {
                value.websites = false
                confirmation = .stop(value)
            } else { Task { await monitor.change(value) } }
        })
    }

    private var period: Binding<Int> {
        Binding(get: { prefs.days }, set: { days in
            var value = prefs
            value.days = days
            if days < prefs.days { confirmation = .shorten(value) }
            else { Task { await monitor.change(value) } }
        })
    }

    private var status: String {
        if monitor.failed { return String(localized: "统计不可用", table: "Settings") }
        if !prefs.enabled { return String(localized: "未记录", table: "Settings") }
        return monitor.session == nil ? String(localized: "等待代理运行", table: "Settings") : String(localized: "正在记录", table: "Settings")
    }

    var body: some View {
        Group {
            WaylineSettingsSection(String(localized: "网络分析", table: "Settings"), icon: SettingsIcon.network) {
                let basic = String(localized: "启用网络分析", table: "Settings")
                WaylineSettingsRow(title: basic, detail: String(localized: "实验性功能，默认关闭。按本机应用和局域网来源 IP 记录流量、服务、出口和规则，仅存本机，默认保留 30 天。", table: "Settings")) {
                    Toggle(basic, isOn: update(\.enabled)).waylineSwitch()
                }.setting(.networkHistory)
                let detail = String(localized: "记录网站访问明细", table: "Settings")
                WaylineSettingsRow(title: detail, detail: String(localized: "从开启时起保存目标域名和 IP。关闭后已有明细保留至到期。", table: "Settings")) {
                    Toggle(detail, isOn: update(\.websites)).waylineSwitch().disabled(!prefs.enabled)
                }.setting(.websiteHistory)
                let retention = String(localized: "统计保留期", table: "Settings")
                WaylineSettingsRow(title: retention, width: .short) {
                    WaylinePicker(title: retention, selection: period,
                                  choices: [1, 7, 30].map { days in
                        (days, days == 1 ? String(localized: "1 天", table: "Settings") : String(localized: "\(days) 天", table: "Settings"))
                    }, style: .compact)
                        .disabled(monitor.usage?.bytes == 0 && !prefs.enabled)
                }
            }.disabled(monitor.usage == nil || monitor.busy)
            WaylineSettingsSection(String(localized: "本机统计数据", table: "Settings"), icon: SettingsIcon.data) {
                WaylineSettingsRow(title: status, detail: monitor.usage?.hasGaps == true ? String(localized: "部分时段的统计不完整。", table: "Settings") : nil) {
                    Text(ByteCountFormatter.string(fromByteCount: monitor.usage?.bytes ?? 0, countStyle: .file))
                }
                if monitor.failed {
                    WaylineSettingsRow(title: String(localized: "无法更新统计，请检查磁盘空间和文件权限后重试。代理仍可使用。", table: "Settings")) {
                        Button(String(localized: "重试", table: "Settings")) { Task { await monitor.change() } }
                    }
                }
                WaylineSettingsRow(title: String(localized: "最早统计时间", table: "Settings")) {
                    if let first = monitor.usage?.earliest { Text(first.formatted(date: .abbreviated, time: .shortened)) }
                    else { Text("暂无数据", tableName: "Settings") }
                }
                WaylineSettingsRow(title: String(localized: "清理统计", table: "Settings")) {
                    Menu(String(localized: "选择范围…", table: "Settings")) {
                        Button(String(localized: "清除今天", table: "Settings")) { confirmation = .clear(.today) }
                        Button(String(localized: "仅清除网站明细", table: "Settings")) { confirmation = .clear(.websites) }
                        Button(String(localized: "清除全部统计", table: "Settings")) { confirmation = .clear(.all) }
                    }.fixedSize()
                        .disabled(monitor.busy || (monitor.usage?.earliest == nil && monitor.usage?.hasGaps != true))
                }
            }
        }
        .task { await monitor.refresh() }
        .alert(confirmation?.title ?? "", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { action in
            Button("取消", role: .cancel) {}
            Button(String(localized: "确认", table: "Settings"), role: .destructive) {
                Task {
                    switch action {
                    case .stop(let prefs), .shorten(let prefs): await monitor.change(prefs)
                    case .clear(let scope): await monitor.change(clear: scope)
                    }
                }
            }.keyboardShortcut(nil)
        } message: { Text($0.message) }
    }
}
