import SwiftUI
import UniformTypeIdentifiers
import WaylineApplication
import WaylineDomain

struct SetupGuide: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    let manual: Bool
    let prepared: Bool
    let error: String?
    let serviceAction: String
    let complete: (CaptureMode?) -> Void
    let skip: () -> Void

    @ViewState private var choosing: Bool
    @ViewState private var choice: CaptureMode?

    init(session: AppSession, manual: Bool, prepared: Bool, error: String?, serviceAction: String,
         complete: @escaping (CaptureMode?) -> Void, skip: @escaping () -> Void) {
        self.session = session
        self.manual = manual
        self.prepared = prepared
        self.error = error
        self.serviceAction = serviceAction
        self.complete = complete
        self.skip = skip
        _choosing = ViewState(initialValue: manual && !session.subscriptions.items.isEmpty)
        _choice = ViewState(initialValue: manual ? session.overview.guideChoice : .system)
    }

    @ViewState private var adding = false
    @ViewState private var pickAfterAdding = false
    @ViewState private var picking = false
    @ViewState private var request: SubscriptionImportRequest?
    @ViewState private var restoring = false
    @ViewState private var restored = false
    @ViewState private var fileError: String?
    @ViewState private var originalIDs = Set<UUID>()
    private var store: SubscriptionStore { session.subscriptions }
    private var preview: Bool { session.overview.local == nil }

    private var readOnly: Bool { manual && !session.overview.canChooseSetupMode }

    var body: some View {
        DialogLayout(size: .standard) {
            VStack(spacing: 10) {
                if choosing {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 52, weight: .medium))
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "globe").font(.system(size: 28, weight: .medium))
                                .background(.background, in: Circle()).offset(x: 10, y: 2)
                        }
                        .foregroundStyle(theme.colors.accent)
                        .frame(height: 76).accessibilityHidden(true)
                } else {
                    WaylineBrandLogo(size: 76)
                }
                Text(choosing ? String(localized: "选择接入方式", table: "Settings") :
                        String(localized: "setup.welcome.title", defaultValue: "Welcome to Wayline", table: "Settings"))
                    .font(theme.fonts.sheetTitle).accessibilityAddTraits(.isHeader)
                Text(choosing ? String(localized: "哪些应用需要使用 Wayline？", table: "Settings") :
                        String(localized: "先添加一份配置，稍后选择如何接入网络。", table: "Settings"))
                    .foregroundStyle(theme.colors.muted)
                if preview { Text("模拟 · 未接管网络", tableName: "Overview").font(theme.fonts.caption) }
            }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
        } content: {
            let shape = RoundedRectangle(cornerRadius: theme.metrics.groupRadius)
            VStack(spacing: 0) {
                if choosing { options.disabled(readOnly) } else { sources }
            }
            .background(theme.materials.dialogGroup, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(theme.materials.cardBorder).allowsHitTesting(false))
            Label(note, systemImage: choosing ? "checkmark.shield" : "lock")
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                .frame(maxWidth: .infinity)
        } footer: {
            DialogFooter(error: fileError ?? error) {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        ForEach(0..<2) { step in
                            Circle().fill(step == (choosing ? 1 : 0) ? theme.colors.accent : theme.colors.muted.opacity(0.35))
                                .frame(width: 8, height: 8)
                        }
                    }.accessibilityHidden(true)
                    Spacer()
                    if manual || !choosing {
                        Button(manual ? String(localized: "关闭") : String(localized: "稍后设置", table: "Settings"), action: skip)
                            .buttonStyle(.waylineSecondary).keyboardShortcut(.cancelAction)
                    }
                    if choosing {
                        Button(String(localized: "上一步", table: "Subscriptions")) { choosing = false }
                            .buttonStyle(.waylineSecondary).keyboardShortcut(manual ? nil : .cancelAction)
                        if !readOnly {
                            Button(actionTitle) { complete(choice) }
                                .buttonStyle(.waylinePrimary).keyboardShortcut(.defaultAction)
                                .disabled(session.installation?.busy == true || session.overview.local?.capture?.managing == true)
                        }
                    } else {
                        if restored || !store.items.isEmpty {
                            Button(String(localized: "下一步", table: "Settings")) { choosing = true }
                                .buttonStyle(.waylinePrimary).keyboardShortcut(.defaultAction)
                        }
                    }
                }.controlSize(.large)
            }
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $adding, onDismiss: {
            if pickAfterAdding {
                pickAfterAdding = false
                picking = true
            } else { advanceAfterImport() }
        }) {
            SubscriptionForm(store: store) { pickAfterAdding = true; adding = false }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.yaml], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): request = SubscriptionImportRequest(urls: urls)
            case .failure: fileError = Subscription.Failure.fileRead.message
            }
        }
        .sheet(item: $request, onDismiss: advanceAfterImport) { request in
            SubscriptionImportDialog(store: store, urls: request.urls)
        }
        .sheet(isPresented: $restoring) {
            if let files = session.maintenance {
                SettingsTransferView(session: session, files: files, mode: .restore) {
                    restored = true
                    choice = session.overview.capture
                    choosing = true
                }
            }
        }
    }

    private func advanceAfterImport() {
        if store.items.contains(where: { !originalIDs.contains($0.id) }) { choosing = true }
    }

    @ViewBuilder private var sources: some View {
        source("link", .blue, String(localized: "添加订阅", table: "Subscriptions"),
               String(localized: "粘贴订阅地址", table: "Settings")) { adding = true }
        DialogDivider()
        source("folder", .indigo, String(localized: "导入本地配置", table: "Settings"),
               String(localized: "选择 Clash 或 Mihomo YAML 文件", table: "Settings")) { picking = true }
        DialogDivider()
        source("clock.arrow.circlepath", .teal, String(localized: "从备份恢复"),
               String(localized: "选择 Wayline 备份文件", table: "Settings")) { restoring = true }
            .disabled(session.maintenance == nil || session.blocksRestore)
    }

    private func source(_ symbol: String, _ color: Color, _ title: String, _ detail: String,
                        action: @escaping () -> Void) -> some View {
        Button {
            fileError = nil
            originalIDs = Set(store.items.map(\.id))
            action()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(.white)
                    .frame(width: 38, height: 38).background(color.gradient, in: RoundedRectangle(cornerRadius: 10))
                copy(title, detail)
                Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted)
            }.padding(.horizontal, 16).contentShape(Rectangle())
        }.buttonStyle(.waylineRow)
    }

    @ViewBuilder private var options: some View {
        option(.system, String(localized: "系统代理"), String(localized: "适用于遵循系统代理设置的应用", table: "Settings"))
        DialogDivider()
        option(.tun, String(localized: "TUN 模式"), String(localized: "让更多应用的流量进入 Wayline", table: "Settings"))
        DialogDivider()
        option(nil, String(localized: "暂不开启", table: "Settings"),
               String(localized: "完成基础设置，稍后手动开启代理", table: "Settings"))
    }

    private func option(_ mode: CaptureMode?, _ title: String, _ detail: String) -> some View {
        let selected = choice == mode && !(readOnly && mode == nil)
        return Button { choice = mode } label: {
            HStack(spacing: 16) {
                Image(systemName: selected ? "circle.inset.filled" : "circle")
                    .font(.system(size: 19)).foregroundStyle(selected ? theme.colors.accent : theme.colors.muted)
                    .accessibilityHidden(true)
                copy(title, detail, badge: mode)
            }.padding(.horizontal, 18).contentShape(Rectangle())
                .background(selected ? theme.colors.accent.opacity(0.09) : .clear)
        }.buttonStyle(.waylineRow)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func copy(_ title: String, _ detail: String, badge: CaptureMode? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(theme.fonts.cardTitle)
                if badge == .system { WaylineTag(String(localized: "推荐", table: "Settings"), kind: .highlighted) }
                if badge == .tun { WaylineStatusBadge(.init(String(localized: "试用", table: "Settings"), .warning), size: .compact) }
            }
            Text(detail).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                .fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
    }

    private var connected: Bool { session.overview.local?.capture?.connected == true }

    private var actionTitle: String {
        if connected {
            switch choice {
            case .system: return String(localized: "开启系统代理", table: "Settings")
            case .tun: return String(localized: "开启 TUN", table: "Settings")
            case nil: return String(localized: "完成")
            }
        }
        return prepared ? serviceAction : String(localized: "安装并授权…")
    }

    private var note: String {
        if !choosing { return String(localized: "添加配置不会更改系统网络设置", table: "Settings") }
        if readOnly { return String(localized: "请在代理停止后更改接入方式。", table: "Settings") }
        if connected {
            return choice == nil ? String(localized: "系统服务已就绪，代理将保持停止。", table: "Settings")
                : String(localized: "系统服务已就绪，开启后将接管网络。", table: "Settings")
        }
        if choice == nil {
            return prepared ? String(localized: "服务验证后，代理将保持停止。", table: "Settings")
                : String(localized: "安装系统服务需要管理员授权，完成后不会开启代理。", table: "Settings")
        }
        if prepared { return String(localized: "服务验证成功后将自动开启所选代理。", table: "Settings") }
        return choice == .tun ? String(localized: "需要管理员授权，验证成功后将自动开启 TUN。", table: "Settings")
            : String(localized: "需要管理员授权，验证成功后将自动开启系统代理。", table: "Settings")
    }
}
