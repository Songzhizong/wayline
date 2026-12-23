import SwiftUI
import WaylineDomain

struct RulePayloadEditor: View {
    @Environment(\.wayline) private var theme
    @Binding var text: String
    let behavior: String
    let readOnly: Bool
    let backup: Bool
    let report: RuleProviderSettings.Report?
    @ViewState private var jump: YAMLTextView.LineJump?
    @ViewState private var revealed = false

    private var hint: String {
        switch behavior {
        case "domain": String(localized: "每行一个域名。+.example.org 包含根域及子域，*.example.org 仅匹配一级子域。", table: "Subscriptions")
        case "ipcidr": String(localized: "每行一个 IPv4 或 IPv6 地址范围，例如 192.0.2.0/24 或 2001:db8::/32。", table: "Subscriptions")
        default: String(localized: "每行一个匹配条件，例如 DOMAIN-SUFFIX,example.org。出口由引用规则指定。", table: "Subscriptions")
        }
    }

    var body: some View {
        DialogSection(title: backup ? String(localized: "备用规则", table: "Subscriptions") : String(localized: "规则内容", table: "Subscriptions")) {
            if backup { Text("外部内容加载前可使用这些规则，成功加载后由外部内容替代。", tableName: "Subscriptions").font(theme.fonts.caption) }
            if !revealed && (readOnly || !text.isEmpty) {
                Button(String(localized: "显示规则内容", table: "Subscriptions")) { revealed = true }.buttonStyle(.waylineGhost).controlSize(.small)
            } else {
                YAMLTextView(text: $text, editable: !readOnly, plain: true, jump: jump)
                    .frame(height: 208)
                    .onAppear { revealed = true }
                if !readOnly { Text(hint).font(theme.fonts.caption).foregroundStyle(theme.colors.muted) }
            }
            HStack {
                if let report {
                    Text("\(report.count) 条 · \(report.errors) 条错误 · \(report.duplicates) 条重复", tableName: "Subscriptions")
                } else { Text("正在检查内容…", tableName: "Subscriptions") }
                Spacer()
                if revealed { Text(readOnly ? String(localized: "⌘F 查找", table: "Subscriptions") : String(localized: "⌘F 查找   ⌥⌘F 替换", table: "Subscriptions")) }
            }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            if let report {
                ForEach(report.examples.indices, id: \.self) { i in
                    let item = report.examples[i]
                    Button(String(localized: "第 \(item.line) 行 · ") + item.message) {
                        revealed = true
                        jump = .init(number: item.line)
                    }.buttonStyle(.plain).foregroundStyle(theme.colors.error)
                }
            }
        }
    }
}
