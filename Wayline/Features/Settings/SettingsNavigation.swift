import SwiftUI
import WaylineDomain
import WaylineApplication

enum SettingsConflictNotice {
    static let title = String(localized: "设置文件已发生变化", table: "Settings")
    static let finder = String(localized: "在 Finder 中显示", table: "Settings")

    static func detail(_ message: String, drafts: Bool, exiting: Bool = false) -> String {
        let retained = exiting ? String(localized: "退出已取消，草稿仍保留在当前会话中。", table: "Settings") : String(localized: "草稿仍保留在当前会话中。", table: "Settings")
        let next = drafts ? retained + String(localized: "请先记录需要保留的更改，再检查文件并重新启动 Wayline。", table: "Settings") :
            String(localized: "请检查设置文件，然后重新启动 Wayline 以读取磁盘上的设置。", table: "Settings")
        return message + "\n\n" + next
    }

    @MainActor static func reveal(_ file: URL) {
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.open(file.deletingLastPathComponent())
        }
    }
}

extension View {
    func settingsStorageAlert(_ failure: SettingsStore.WriteFailure?, hasDrafts: Bool = false,
                              dismiss: @escaping () -> Void) -> some View {
        let title = failure?.conflictingFile == nil ? String(localized: "设置存储", table: "Settings") : SettingsConflictNotice.title
        let visible = Binding(get: { failure != nil }, set: { if !$0 { dismiss() } })
        return alert(title, isPresented: visible, presenting: failure) { error in
            Button("好") {}.keyboardShortcut(.defaultAction)
            if let file = error.conflictingFile {
                Button(SettingsConflictNotice.finder) { SettingsConflictNotice.reveal(file) }
            }
        } message: { error in
            Text(error.conflictingFile == nil ? error.message :
                 SettingsConflictNotice.detail(error.message, drafts: hasDrafts))
        }
    }
}

struct SettingLocation: Equatable {
    let token = UUID()
    let field: SettingID
    let level: SettingsDiagnostic.Level?
    var reason: String?
    var showStartIssues = false
    var address: String?
    var item: SettingItem { SettingItem[field] }

    @MainActor func resolved(in session: AppSession) -> Self {
        let kernel = session.kernelEditor.draft
        let advanced = session.overview.settings.settings.advanced
        func explain(_ id: SettingID, _ reason: String) -> Self {
            Self(field: id, level: level, reason: reason)
        }
        if let timing = KernelSettings.Timing.allCases.first(where: { $0.field == field }) {
            if session.kernelEditor.shows(timing) { return self }
            if timing == .testInterval { return explain(.automatic, String(localized: "开启定时测速后可设置测速间隔。", table: "Settings")) }
            return explain(.keepAlive, String(localized: "开启连接保活后可设置\(item.title)。", table: "Settings"))
        }
        if kernel.sniffer.mode != .custom, [.protocols, .override, .force, .skip].contains(field) {
            return explain(.sniffer, String(localized: "将嗅探模式设为「自定义」后可设置\(item.title)。", table: "Settings"))
        }
        if session.overview.settings.issues.contains(where: { $0.id == field }) { return self }
        switch field {
        case .auth where !session.proxyEditor.allowLan:
            return explain(.lan, String(localized: "开启「允许局域网连接」后可设置局域网认证。", table: "Settings"))
        case .lanAddress where !session.proxyEditor.allowLan:
            return explain(.lan, String(localized: "开启「允许局域网连接」后可查看局域网代理地址。", table: "Settings"))
        case .rateStyle, .refresh, .hideRates:
            if !session.menuStatus.showsRates { return explain(.rates, String(localized: "开启实时网速后可设置\(item.title)。", table: "Settings")) }
        case .manual where session.captureEditor.system.draft.automatic:
            return explain(.services, String(localized: "切换到手动选择后可管理网络服务。", table: "Settings"))
        case .strict where !session.captureEditor.tun.draft.autoRoute:
            return explain(.strict, String(localized: "开启自动配置路由后可设置严格路由。", table: "Settings"))
        case .cleanup, .retention, .limit:
            if !advanced.saveToDisk { return explain(.disk, String(localized: "开启保存日志到磁盘后可设置\(item.title)。", table: "Settings")) }
            if field == .retention && !advanced.autoCleanup { return explain(field, String(localized: "开启自动清理后可设置保留时间。", table: "Settings")) }
        default: break
        }
        return self
    }
}

@MainActor @Observable
final class SettingsNavigation {
    var category = SettingsCategory.proxy
    var destination: Destination?
    var settingsRequested = false
    var searchRequested = false
    var showingGuide = false
    var reopen = false
    var request: SettingLocation?
    var openPanel: (() -> Void)?

    func show(_ field: SettingID, level: SettingsDiagnostic.Level? = nil) {
        request = SettingLocation(field: field, level: level)
    }

    func repair(_ block: SettingsStore.StartBlock) {
        guard let issue = block.issues.first else { return }
        request = SettingLocation(field: issue.id, level: .error, showStartIssues: block.issues.count > 1)
    }

    func showFailure(_ failure: SettingsDrafts.Failure, title: String, exiting: Bool = false) {
        Task { @MainActor in
            openPanel?()
            let alert = NSAlert()
            if let file = failure.conflictingFile {
                alert.messageText = exiting ? String(localized: "无法保存并退出", table: "Settings") : SettingsConflictNotice.title
                alert.informativeText = SettingsConflictNotice.detail(failure.message, drafts: true, exiting: exiting)
                alert.addButton(withTitle: String(localized: "好"))
                alert.addButton(withTitle: SettingsConflictNotice.finder)
                if alert.runModal() == .alertSecondButtonReturn { SettingsConflictNotice.reveal(file) }
                return
            }
            alert.messageText = title
            let context = failure.field.map { failure.page.localizedTitle + " · " + SettingItem[$0].localizedGroup + "\n" } ?? ""
            let retained = exiting ? String(localized: "所有草稿均已保留，Wayline 将继续运行。", table: "Settings") : String(localized: "所有草稿均已保留。", table: "Settings")
            alert.informativeText = context + failure.message + "\n\n" + retained
            alert.addButton(withTitle: String(localized: "好"))
            alert.runModal()
            if let field = failure.field { show(field, level: .error) }
        }
    }
}

private enum LocationKey: EnvironmentKey {
    static let defaultValue: SettingLocation? = nil
}

extension EnvironmentValues {
    var settingLocation: SettingLocation? {
        get { self[LocationKey.self] }
        set { self[LocationKey.self] = newValue }
    }
}

extension View {
    func setting(_ field: SettingID) -> some View {
        modifier(SettingAnchor(field: field))
    }
}

private struct SettingAnchor: ViewModifier {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let field: SettingID

    func body(content: Content) -> some View {
        let active = location?.field == field
        let color = switch location?.level {
        case .error: theme.colors.error
        case .warning: theme.colors.warning
        default: theme.colors.accent
        }
        content
            .background {
                if active, let location {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(color.opacity(0.11))
                        .stroke(color, lineWidth: theme.increasedContrast ? 2 : 1)
                        .padding(.horizontal, -5)
                        .padding(.vertical, -4)
                        .background { RevealSetting(token: location.token) }
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: active)
    }
}

/// Only the mounted destination participates. Its enclosing clip view already excludes
/// banners, segmented controls and the draft action bar.
private struct RevealSetting: NSViewRepresentable {
    let token: UUID

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        guard view.token != token else { return }
        view.token = token
        view.schedule()
    }

    final class Anchor: NSView {
        var token: UUID?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let document = enclosingScrollView?.documentView else { return }
            // Port reports and disclosure groups can resize content above the target.
            document.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(documentChanged),
                name: NSView.frameDidChangeNotification, object: document)
            schedule()
        }

        @objc private func documentChanged() { schedule() }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            schedule()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if newSize != .zero { schedule() }
        }

        func schedule() {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, let scroll = enclosingScrollView,
                      let document = scroll.documentView, bounds.height > 0 else { return }
                let rect = convert(bounds, to: document).insetBy(dx: 0, dy: -7)
                var visible = scroll.documentVisibleRect
                let inset = scroll.contentInsets
                visible.origin.y += document.isFlipped ? inset.top : inset.bottom
                visible.size.height -= inset.top + inset.bottom
                guard rect.minY < visible.minY || rect.maxY > visible.maxY else { return }
                let offset = max(0, (visible.height - rect.height) / 3)
                let y = document.isFlipped ? rect.minY - offset : rect.maxY + offset - visible.height
                document.scroll(NSPoint(x: visible.minX, y: y - (document.isFlipped ? inset.top : inset.bottom)))
            }
        }
    }
}
