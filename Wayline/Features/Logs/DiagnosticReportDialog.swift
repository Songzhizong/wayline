import SwiftUI
import UniformTypeIdentifiers
import WaylineApplication

struct DiagnosticReportDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let report: DiagnosticReport
    let session: AppSession
    @ViewState private var saving = false
    @ViewState private var failure: String?

    var body: some View {
        FrostDialog(size: .large, title: String(localized: "导出诊断报告", table: "Logs"),
                    subtitle: String(localized: "仅含本次会话，与列表筛选无关。已隐藏地址、名称和凭据，分享前请检查以下内容。", table: "Logs"),
                    symbol: "doc.text.magnifyingglass", icon: AnyView(RoutingGlyph.diagnostics.image), error: failure, busy: saving,
                    shortcut: .submitAndSave, cancel: { dismiss() },
                    primary: String(localized: "保存报告…", table: "Logs"), submit: save) {
            ReportText(text: report.text)
                .frame(height: 390)
                .clipShape(RoundedRectangle(cornerRadius: theme.metrics.small))
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Wayline-Diagnostics.txt"
        failure = nil
        saving = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { saving = false; return }
            Task {
                defer { saving = false }
                do {
                    try await Task.detached(priority: .utility) { [files = session.maintenance, text = report.text] in
                        try files?.checkExport(url)
                        try text.write(to: url, atomically: true, encoding: .utf8)
                    }.value
                    session.log(.reportExported)
                    dismiss()
                } catch {
                    session.log(.reportExportFailed)
                    failure = String(localized: "无法保存报告，请检查权限并选择应用数据目录以外的位置。", table: "Logs")
                }
            }
        }
    }
}

private struct ReportText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            view.textContainerInset = NSSize(width: 10, height: 10)
            view.string = text
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
