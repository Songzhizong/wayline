import SwiftUI
import WaylineApplication
import WaylineDomain

struct DiagnosticsPanel: View {
    @Environment(\.wayline) private var theme
    @Bindable var feedback: SettingsFeedback
    let check: () -> Void
    let canExport: Bool
    let export: (SettingsReport) -> Void

    private func impact(_ item: SettingsDiagnostic) -> String? {
        guard item.level == .error else { return nil }
        if item.id == .binding { return String(localized: "影响代理启动，不影响备份。", table: "Settings") }
        let fields = item.targets.map { item.field(for: $0) }
        guard let issue = feedback.report?.parameterIssues.first(where: { fields.contains($0.id) }) else {
            return item.id == .services ? String(localized: "影响系统代理启动，不影响备份。", table: "Settings") : nil
        }
        let target: String
        switch issue.scope {
        case .all: target = String(localized: "所有代理", table: "Settings")
        case .system: target = String(localized: "系统代理")
        case .tun: target = "TUN"
        case .capture: target = String(localized: "系统代理和 TUN", table: "Settings")
        case .preferences: return String(localized: "影响数据备份，不阻止当前代理启动。", table: "Settings")
        }
        return String(localized: "影响\(target)启动、数据备份。", table: "Settings")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !feedback.presentation.changed.isEmpty {
                WaylineSettingsRow(title: String(localized: "检查范围", table: "Settings"), width: .wide) {
                    WaylineSegments(title: String(localized: "检查范围", table: "Settings"), values: [false, true], selection: $feedback.includeDrafts) {
                        $0 ? String(localized: "包含未保存更改") : String(localized: "已保存设置")
                    }
                        .disabled(feedback.checking)
                }
            }
            Text("检查本地参数、IPv4 TCP 端口、网卡和网络服务，不连接外部服务。端口状态仅反映检查时的情况，启动前会重新检测。", tableName: "Settings")
                .foregroundStyle(.secondary)
            HStack {
                Button(String(localized: "开始检查", table: "Settings"), action: check)
                    .buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(feedback.checking)
                if let report = feedback.report {
                    Button(String(localized: "导出脱敏报告", table: "Settings")) { export(report) }.buttonStyle(.waylineSecondary).controlSize(.regular)
                        .disabled(!canExport || feedback.staleReason != nil || feedback.checking)
                }
            }
            if let report = feedback.report {
                Divider()
                if let reason = feedback.staleReason {
                    Label(reason, systemImage: "arrow.clockwise")
                        .foregroundStyle(theme.colors.warning)
                } else {
                    HStack {
                        Text(report.summary).fontWeight(.medium)
                        Spacer()
                        Text(report.date, style: .time).foregroundStyle(.secondary)
                    }
                    Text(String(localized: "检查时为", table: "Settings") + report.engine + " · " + report.input.settings.captureMode)
                        .foregroundStyle(.secondary)
                    let issues = report.rows.filter { $0.level != .passed }
                    if issues.isEmpty {
                        Label(String(localized: "已完成检查，未发现配置问题。", table: "Settings"), systemImage: "checkmark.circle")
                            .foregroundStyle(theme.colors.success)
                    }
                    ForEach(issues) { item in
                        theme.listDivider
                        HStack(alignment: .top, spacing: 8) {
                            DiagnosticIcon(level: item.level).accessibilityLabel(item.level.title)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.id.localizedTitle).font(theme.fonts.secondaryNavigation)
                                Text(item.detail).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let impact = impact(item) {
                                    Text(impact).font(theme.fonts.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if item.id == .excludedBypass {
                                    BypassCoverageButton(feedback: feedback, report: report)
                                }
                                HStack(spacing: 12) {
                                    ForEach(item.targets, id: \.self) { target in
                                        Button(String(localized: "查看\(target.localizedTitle)")) { feedback.navigation.show(item.field(for: target), level: item.level) }
                                    }
                                }.buttonStyle(.waylineGhost).controlSize(.small)
                            }
                        }.waylineListRow(.detailed, interactive: false)
                    }
                    let passed = report.rows.filter { $0.level == .passed }
                    if !passed.isEmpty {
                        DisclosureGroup(String(localized: "已通过的检查（\(passed.count)）", table: "Settings")) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(passed) { item in
                                    Label(item.id.localizedTitle, systemImage: "checkmark.circle")
                                        .waylineListRow(.compact, interactive: false)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.disclosureGroupStyle(WaylineDisclosureStyle())
                    }
                    Text("\(SettingsReport.limitations)").foregroundStyle(.secondary)
                }
            }
        }
        .font(theme.fonts.compactBody)
        .onChange(of: feedback.presentation.changed.isEmpty, initial: true) { _, empty in
            if empty { feedback.includeDrafts = false }
        }
    }
}
