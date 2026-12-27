import SwiftUI
import WaylineDomain

struct AppearanceSettingsView: View {
    typealias Appearance = AppSettings.Appearance
    @Environment(\.wayline) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var status: MenuBarStatus
    let model: OverviewModel

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                HStack {
                    Text("外观").font(theme.fonts.contentTitle)
                    Spacer()
                    SettingsDefaultsButton(field: .appearanceDefaults, isDefault: status.appearance == Appearance(),
                                           detail: String(localized: "将恢复外观模式、透明度、流量显示和菜单栏设置。", table: "Settings")) {
                        status.appearance = Appearance()
                    }
                }
                display
                menu
            }
            .font(theme.fonts.body)
            .disabled(model.settings.loadError != nil)
            .padding(theme.metrics.large)
        }
    }

    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View {
        WaylineSettingsRow(title: title) {
            Toggle(title, isOn: value).waylineSwitch()
        }
    }

    private var display: some View {
        WaylineSettingsSection(String(localized: "界面与流量", table: "Settings"), icon: SettingsIcon.appearance) {
            WaylineSettingsRow(title: String(localized: "外观模式", table: "Settings"), width: .wide) {
                WaylineSegments(title: String(localized: "外观模式", table: "Settings"), values: [.system, .light, .dark],
                                selection: $status.appearance.scheme) {
                    switch $0 {
                    case .system: String(localized: "系统")
                    case .light: String(localized: "浅色")
                    case .dark: String(localized: "深色")
                    }
                }
            }.setting(.scheme)
            toggle(String(localized: "降低透明度", table: "Settings"), $status.appearance.reduceTransparency).setting(.transparency)
            Divider()
            WaylineSettingsRow(title: String(localized: "流量计量方式", table: "Settings"), width: .wide) {
                WaylineSegments(title: String(localized: "流量计量方式", table: "Settings"), values: [false, true], selection: $status.appearance.bits) {
                    $0 ? String(localized: "比特 (b)", table: "Settings") : String(localized: "字节 (B)", table: "Settings")
                }
            }.setting(.bits)
            WaylineSettingsRow(title: String(localized: "网速显示单位", table: "Settings"), width: .wide) {
                WaylineSegments(title: String(localized: "网速显示单位", table: "Settings"), values: [.automatic, .kilo, .mega],
                                selection: $status.appearance.scale) {
                    switch $0 {
                    case .automatic: String(localized: "自动")
                    case .kilo: status.appearance.bits ? "Kb/s" : "KB/s"
                    case .mega: status.appearance.bits ? "Mb/s" : "MB/s"
                    }
                }
            }.setting(.scale)
        }
    }

    private var menu: some View {
        WaylineSettingsSection(String(localized: "菜单栏", table: "Settings"), icon: SettingsIcon.menuBar) {
            let icon = RouteIcon(model: model, sample: status.sample, reduceMotion: reduceMotion)
            HStack {
                Text("当前预览", tableName: "Settings").font(theme.fonts.caption).foregroundStyle(.secondary)
                Spacer()
                Image(nsImage: icon.image()).renderingMode(.template).accessibilityLabel(icon.label)
            }.padding(8).waylineControlSurface().padding(.top, theme.metrics.medium)
            if icon.cat && !status.appearance.showsCat {
                Text("没有其他可见内容时，自动显示猫咪图标以保留菜单入口。", tableName: "Settings")
                    .font(theme.fonts.caption).foregroundStyle(.secondary)
            }
            toggle(String(localized: "显示猫咪状态图标", table: "Settings"), $status.appearance.showsCat).setting(.cat)
            toggle(String(localized: "显示实时网速"), $status.showsRates).setting(.rates)
            if status.showsRates {
                WaylineSettingsRow(title: String(localized: "网速显示样式", table: "Settings"), width: .wide) {
                    WaylineSegments(title: String(localized: "网速显示样式", table: "Settings"), values: [false, true],
                                    selection: $status.appearance.singleLine) { $0 ? String(localized: "单行", table: "Settings") : String(localized: "双行", table: "Settings") }
                }.setting(.rateStyle)
                WaylineSettingsRow(title: String(localized: "刷新间隔", table: "Settings"), width: .wide) {
                    WaylineSegments(title: String(localized: "刷新间隔", table: "Settings"), values: [1, 2, 5],
                                    selection: $status.appearance.refreshSeconds) { String(localized: "\($0) 秒", table: "Settings") }
                }.setting(.refresh)
                toggle(String(localized: "停止代理时隐藏网速", table: "Settings"), $status.appearance.hideStoppedRates).setting(.hideRates)
            }
            Divider()
            toggle(String(localized: "显示当前路由模式", table: "Settings"), $status.appearance.showsMode).setting(.mode)
            toggle(String(localized: "显示默认代理节点", table: "Settings"), $status.appearance.showsNode).setting(.node)
        }
    }
}
