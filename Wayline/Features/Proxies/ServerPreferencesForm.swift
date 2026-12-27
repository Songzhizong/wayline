import SwiftUI
import WaylineDomain

struct ServerPreferencesForm: View {
    @Environment(\.wayline) private var theme
    @Binding var preferences: ServerPreferences

    var embedded = false

    static func summary(_ preferences: ServerPreferences) -> String {
        let region = names[preferences.country] ?? String(localized: "地区自动识别", table: "Proxies")
        let check = switch preferences.mode {
        case .global: String(localized: "检测跟随全局", table: "Proxies")
        case .connection: String(localized: "仅检测代理连接", table: "Proxies")
        case .custom: String(localized: "自定义测速地址")
        }
        return region + " · " + check
    }

    private static let names = Dictionary(uniqueKeysWithValues: ServerRegion.codes.map {
        ($0, Locale.current.localizedString(forRegionCode: $0) ?? $0)
    })
    private static let codes = names.keys.sorted { (names[$0] ?? "").localizedStandardCompare(names[$1] ?? "") == .orderedAscending }

    var body: some View {
        DialogSection(title: String(localized: "地区与检测", table: "Proxies"), icon: embedded ? .domain : nil) {
            WaylineSearchPicker(title: String(localized: "国家或地区", table: "Proxies"), placeholder: String(localized: "自动识别", table: "Proxies"), choices: Self.codes,
                                selection: $preferences.country, labels: Self.names) { code, title in
                AnyView(MemberLabel(title, region: .country(code)))
            }
            WaylineFormField(title: String(localized: "检测方式", table: "Proxies"), inline: true) {
                Spacer()
                WaylinePicker(title: String(localized: "检测方式", table: "Proxies"), selection: $preferences.mode,
                    choices: [(.global, String(localized: "跟随全局设置", table: "Proxies")), (.connection, String(localized: "仅检测代理连接", table: "Proxies")), (.custom, String(localized: "自定义测速地址"))],
                    fillsWidth: false)
            }
            if preferences.mode == .custom {
                DialogField(title: String(localized: "测速地址"), text: $preferences.address, prompt: "https://service.example.com/health")
                Text("通过此代理发送 HEAD 请求，收到 HTTP 响应即计时，不跟随重定向。", tableName: "Proxies")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            } else if preferences.mode == .connection {
                Text("仅检查代理连接，不访问测速地址。", tableName: "Proxies").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }
}
