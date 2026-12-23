import SwiftUI
import WaylineDomain
import WaylineApplication
import WaylinePersistence

struct StartupBanner: View {
    @Environment(\.wayline) private var theme
    let store: SettingsStore
    let navigation: SettingsNavigation
    let block: SettingsStore.StartBlock

    var body: some View {
        HStack(spacing: 10) {
            if let issue = block.issues.first {
                Label(block.title + " · " + issue.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(theme.colors.warning).fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "查看并修复", table: "Settings")) { navigation.repair(block) }.buttonStyle(.waylineGhost).controlSize(.small)
            } else {
                Label("参数已修复，可重新检查。", systemImage: "checkmark.circle").foregroundStyle(theme.colors.success)
            }
            Spacer(minLength: 0)
            Button(block.retryTitle) { store.retryStart() }.buttonStyle(.waylineSecondary).controlSize(.small)
            Button("关闭提示", systemImage: "xmark") { store.dismissStartBlock() }
                .buttonStyle(.waylineIcon).controlSize(.small).help("关闭提示")
        }.font(theme.fonts.compactBody).padding(.horizontal, 16).padding(.vertical, 10)
    }
}

struct SettingsHealthView: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    let review: () -> Void
    @ViewState private var previous = MaintenanceFiles.Previous.missing
    @ViewState private var restoring = false
    private var store: SettingsStore { session.overview.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(String(localized: "已保存的设置有 \(store.issues.count) 项参数错误，修复前暂停导出和备份。", table: "Settings"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(theme.colors.warning)
            HStack {
                Button(String(localized: "查看问题", table: "Settings"), action: review).buttonStyle(.waylinePrimary).controlSize(.regular)
                if case .valid = previous {
                    Button(String(localized: "恢复上一版…", table: "Settings")) { restoring = true }.disabled(session.blocksRestore)
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                        .help(session.restoreDraftNotice ?? String(localized: "恢复上一版已保存的设置。", table: "Settings"))
                }
                Button(String(localized: "更多恢复选项…", table: "Settings")) { session.navigation.show(.importSettings) }
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                Spacer(minLength: 0)
                switch previous {
                case .valid: Text("上一版已保护", tableName: "Settings")
                case .missing: Text("暂无上一版", tableName: "Settings")
                case .invalid: Text("上一版不可用", tableName: "Settings")
                }
            }
        }
        .font(theme.fonts.compactBody)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .task {
            if let files = session.maintenance {
                previous = await Task.detached(priority: .utility) { files.previousStatus() }.value
            }
        }
        .sheet(isPresented: $restoring) {
            if let files = session.maintenance {
                SettingsTransferView(session: session, files: files, mode: .previous)
            }
        }
    }
}
