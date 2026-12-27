import SwiftUI
import WaylineApplication
import WaylineDomain

struct BypassCoverageButton: View {
    let feedback: SettingsFeedback
    var report: SettingsReport?
    @ViewState private var details: Details?
    @ViewState private var destination: SettingLocation?

    private struct Details: Identifiable {
        let id = UUID()
        let coverage: BypassCoverage
        let saved: Bool
    }

    var body: some View {
        Button(String(localized: "查看明细", table: "Settings")) {
            let input = report?.input ?? feedback.drafts.diagnosticInput(.page(.capture))
            if let coverage = input.bypassCoverageDetails() {
                details = Details(coverage: coverage, saved: input.scope == .saved)
            }
        }.buttonStyle(.waylineGhost).controlSize(.small)
        .sheet(item: $details, onDismiss: {
            if let destination {
                feedback.navigation.request = destination
                self.destination = nil
            }
        }) { item in
            CoverageSheet(coverage: item.coverage, saved: item.saved) { field, address in
                destination = SettingLocation(field: field, level: .info, address: address)
                details = nil
            }
        }
    }
}

private struct CoverageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    @Environment(\.dialogHeight) private var height
    let coverage: BypassCoverage
    let saved: Bool
    let locate: (SettingID, String) -> Void
    @ViewState private var selected: String?
    @FocusState private var listFocused: Bool

    var body: some View {
        let match = coverage.matches.first { $0.id == selected }
        let addresses = match.map { coverage.exclusions(for: $0) } ?? []
        let listHeight = max(90, min(180, (height - 310) / 2))
        FrostDialog(size: .standard, title: String(localized: "绕过地址与 TUN 排除网段", table: "Settings"),
                    subtitle: (saved ? String(localized: "已保存设置") : String(localized: "当前设置", table: "Settings")) + String(localized: " · 选择地址查看网段。报告仅导出统计。", table: "Settings"),
                    symbol: "arrow.triangle.branch", primary: String(localized: "完成"), submit: { dismiss() }) {
            HStack {
                Text("绕过地址（\(coverage.matches.count)）", tableName: "Settings").font(theme.fonts.label)
                Spacer()
                if let match {
                    Button(String(localized: "定位绕过地址", table: "Settings")) { locate(.bypass, match.address) }
                        .buttonStyle(.waylineGhost).controlSize(.small)
                }
            }
            List(coverage.matches, selection: $selected) { row in
                HStack {
                    Text(row.address).monospaced()
                    Spacer()
                    Text(row.fullyCovered ? String(localized: "完全覆盖", table: "Settings") : String(localized: "部分重叠", table: "Settings")).fixedSize()
                }
                .waylineScrollContent(parentInset: theme.metrics.section)
                .foregroundStyle(selected == row.id && listFocused
                                 ? Color(nsColor: .alternateSelectedControlTextColor) : theme.colors.ink)
            }
            .waylineNativeList(parentInset: theme.metrics.section).frame(height: min(listHeight, max(64, CGFloat(coverage.matches.count) * 30 + 16)))
            .focused($listFocused)
            .accessibilityLabel(String(localized: "绕过地址及覆盖情况", table: "Settings"))
            .onAppear { selected = coverage.matches.first?.id }
            Text("对应的 TUN 排除网段（\(addresses.count)）", tableName: "Settings").font(theme.fonts.label)
            List(addresses, id: \.self) { address in
                HStack {
                    Text(address).monospaced()
                    Spacer()
                    Button(String(localized: "定位网段", table: "Settings")) { locate(.excluded, address) }
                        .buttonStyle(.waylineGhost).controlSize(.small)
                        .accessibilityLabel(String(localized: "定位排除网段 ", table: "Settings") + address)
                }
                .waylineScrollContent(parentInset: theme.metrics.section)
            }
            .waylineNativeList(parentInset: theme.metrics.section).frame(height: min(listHeight, max(54, CGFloat(addresses.count) * 30 + 16)))
            .accessibilityLabel(String(localized: "对应的 TUN 排除网段", table: "Settings"))
        }
    }
}

struct CaptureAddressEditor: View {
    @Environment(\.settingLocation) private var location
    @Binding var text: String
    let field: SettingID
    let title: String
    var placeholder = ""
    @ViewState private var selection: TextSelection?
    @FocusState private var focused: Bool

    var body: some View {
        WaylineEditor(title: title, focused: focused, monospaced: true,
                      placeholder: text.isEmpty ? placeholder : "") {
            TextEditor(text: $text, selection: $selection).focused($focused)
        }
        .task(id: location?.token) {
            guard location?.field == field, let address = location?.address,
                  let range = BypassCoverage.sourceRange(of: address, in: text, excluded: field == .excluded)
            else { return }
            focused = true
            selection = TextSelection(range: range)
        }
    }
}
