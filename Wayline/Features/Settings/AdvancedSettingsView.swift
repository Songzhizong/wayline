import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylinePersistence
import UniformTypeIdentifiers

enum AdvancedSection: String, CaseIterable {
    case service = "系统服务", logs = "日志与诊断", storage = "数据管理", backups = "备份与恢复"
}

private enum MaintenanceAction: String, Identifiable {
    case delays = "清除测速缓存", traffic = "清除流量图历史", logs = "清除应用日志", reset = "重置全局设置"
    var id: Self { self }
    var detail: String {
        switch self {
        case .reset: String(localized: "通用、外观、本地代理、网络接管、内核和高级偏好将恢复默认值。保留登录项、代理认证、运行选择、收藏、配置来源和「我的代理」数据。确认后立即写入设置文件。", table: "Settings")
        case .logs: String(localized: "删除磁盘上的应用日志，保留本次会话记录和订阅更新历史。", table: "Settings")
        case .delays: String(localized: "移除当前会话的节点测速结果，保留节点和收藏。", table: "Settings")
        case .traffic: String(localized: "清空当前概览中的历史流量曲线，不中断代理。", table: "Settings")
        }
    }
}

struct AdvancedSettingsView: View {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    let session: AppSession
    @ViewState private var section = AdvancedSection.service
    @ViewState private var action: MaintenanceAction?
    @ViewState private var result: WaylineStatus?
    @ViewState private var usage: Int64?
    @ViewState private var previous = MaintenanceFiles.Previous.missing
    @ViewState private var confirmExport = false
    @ViewState private var uninstall = false
    @ViewState private var updatingApp = false
    private var hasBackup: Bool {
        if case .valid = previous { return true }
        return false
    }
    @ViewState private var transfer: TransferMode?
    private var files: MaintenanceFiles? { session.maintenance }
    private var store: SettingsStore { session.overview.settings }
    private var prefs: AdvancedSettings { store.settings.advanced }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text("高级").font(theme.fonts.pageTitle).frame(maxWidth: .infinity, alignment: .leading)
                WaylineSegments(title: String(localized: "高级分类", table: "Settings"), values: AdvancedSection.allCases, selection: $section) { $0.localizedTitle }
                    .frame(maxWidth: .infinity)
            }.padding(.horizontal, 20).padding(.top, 20)
            if let result {
                WaylineNotice(result.title, kind: result.tone == .success ? .success : .error)
                    .dismissible { self.result = nil }
                    .padding(.horizontal, theme.metrics.large).padding(.top, theme.metrics.small)
            }
            WaylineScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                    switch section {
                    case .service: service
                    case .logs: logging
                    case .storage: storage
                    case .backups: backup
                    }
                }.padding(20)
            }.id(section)
        }
        .font(theme.fonts.body)
        .onChange(of: location, initial: true) { _, destination in
            guard let destination, let match = AdvancedSection(rawValue: destination.item.group) else { return }
            section = match
        }
        .sheet(isPresented: $uninstall) {
            if let installation = session.installation {
                RemovalDialog(session: session, installation: installation)
            }
        }
        .onChange(of: section) { result = nil }
        .alert(String(localized: "准备更新并退出 Wayline？", table: "Settings"), isPresented: $updatingApp) {
            Button("取消", role: .cancel) {}
            Button(String(localized: "准备更新并退出", table: "Settings")) {
                Task { await session.installation?.maintain(session, uninstall: false, deleteData: false) }
            }
        } message: {
            Text("先将当前应用保存为 ZIP，替换上一次更新备份，再恢复系统代理、停止内核并注销后台服务。保留登录偏好和个人数据。退出后将新版 Wayline 拖入“应用程序”并替换旧版，更新后请重新注册服务。", tableName: "Settings")
        }
        .sheet(item: $transfer) { mode in
            if let files {
                SettingsTransferView(session: session, files: files, mode: mode)
            }
        }
        .alert(String(localized: "导出已保存的设置？", table: "Settings"), isPresented: $confirmExport) {
            Button("取消", role: .cancel) {}
            Button(String(localized: "导出已保存设置", table: "Settings")) { exportSettings() }
        } message: {
            Text(session.drafts.changed.map(\.localizedTitle).joined(separator: "、") + String(localized: "有未保存的更改，本次导出不会包含这些更改。", table: "Settings"))
        }
        .alert((action?.localizedTitle ?? "") + "？",
               isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
               presenting: action) { item in
            Button("取消", role: .cancel) {}
            Button(item.localizedTitle, role: .destructive) { perform(item) }
                .keyboardShortcut(nil)
        } message: { item in
            Text(item == .reset ? resetDetail : item.detail)
        }
    }

    private var resetDetail: String {
        store.canRecover ? String(localized: "将单独保留损坏文件，并立即写入默认设置。原代理认证需要重新配置。登录项、运行选择、收藏、配置来源和「我的代理」数据保持不变。", table: "Settings") : MaintenanceAction.reset.detail
    }

    private func binding<T>(_ key: WritableKeyPath<AdvancedSettings, T>) -> Binding<T> {
        Binding(get: { prefs[keyPath: key] }, set: { value in
            _ = store.update { $0.advanced[keyPath: key] = value }
        })
    }

    private func note(_ text: String) -> some View {
        Text(text).font(theme.fonts.compactBody).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var service: some View {
        Group {
            SystemServiceCard(session: session) {
                session.navigation.show(.diagnostics)
                diagnose()
            }.setting(.service)
            if let installation = session.installation {
                WaylineSettingsSection(String(localized: "应用管理", table: "Settings"), symbol: "app.badge", spacing: theme.metrics.small) {
                    WaylineSettingsRow(title: String(localized: "代理出现故障时通知我", table: "Settings")) {
                        NetworkAlertsToggle(installation: installation)
                    }
                    HStack {
                        Button(String(localized: "准备更新…", table: "Settings")) { updatingApp = true }.disabled(installation.preview)
                            .buttonStyle(.waylineSecondary).controlSize(.regular)
                        Spacer()
                        Button(String(localized: "卸载 Wayline…", table: "Settings"), role: .destructive) {
                            installation.message = nil
                            uninstall = true
                        }.disabled(installation.preview).buttonStyle(.waylineSecondary).controlSize(.regular)
                    }
                    note(String(localized: "卸载前会先恢复系统代理设置，默认保留个人数据。", table: "Settings"))
                    if let error = installation.message { WaylineNotice(error, kind: .error) }
                }.disabled(installation.busy || session.overview.local?.capture?.managing == true)
            }
            WaylineSettingsSection(String(localized: "网络恢复", table: "Settings"), symbol: "arrow.counterclockwise", spacing: theme.metrics.small) {
                note(String(localized: "关闭接管后恢复仍由 Wayline 管理的设置。如提示残留，请重新批准服务并检查连接，或按应急恢复文档执行独立恢复。", table: "Settings"))
                Button(String(localized: "查看本地诊断", table: "Settings")) { session.navigation.show(.diagnostics); diagnose() }
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
            }
        }
    }

    private func level(_ name: String, _ key: WritableKeyPath<AdvancedSettings, AdvancedSettings.Level>) -> some View {
        WaylineSettingsRow(title: name, width: .short) {
            WaylinePicker(title: name, selection: binding(key),
                          choices: AdvancedSettings.Level.allCases.map { ($0, $0.displayTitle) }, style: .compact)
        }
    }

    private func toggle(_ name: String, _ key: WritableKeyPath<AdvancedSettings, Bool>) -> some View {
        WaylineSettingsRow(title: name) {
            Toggle(name, isOn: binding(key)).waylineSwitch()
        }
    }

    private var logging: some View {
        Group {
            WaylineSettingsSection(String(localized: "日志与隐私", table: "Settings"), symbol: "doc.text") {
                level(String(localized: "应用日志级别", table: "Settings"), \.appLevel).setting(.appLevel)
                level(String(localized: "内核日志级别", table: "Settings"), \.kernelLevel).setting(.kernelLevel)
                toggle(String(localized: "保存日志到磁盘", table: "Settings"), \.saveToDisk).setting(.disk)
                if !prefs.isValid { note(String(localized: "日志参数超出范围，请将无效项恢复为默认值。", table: "Settings")) }
                if prefs.saveToDisk || !prefs.isValid {
                    toggle(String(localized: "自动清理过期日志", table: "Settings"), \.autoCleanup).setting(.cleanup)
                    WaylineSettingsRow(title: String(localized: "保留时间", table: "Settings")) {
                        if (1...365).contains(prefs.retentionDays) {
                            WaylineCommittedNumber(title: String(localized: "保留时间", table: "Settings"), value: binding(\.retentionDays), bounds: 1...365, unit: String(localized: "天"))
                        } else {
                            Text("\(prefs.retentionDays) 天", tableName: "Settings").monospacedDigit()
                            Button("恢复默认") { binding(\.retentionDays).wrappedValue = AdvancedSettings().retentionDays }
                                .buttonStyle(.waylineGhost).controlSize(.small)
                        }
                    }.disabled(!prefs.autoCleanup && (1...365).contains(prefs.retentionDays)).setting(.retention)
                    WaylineSettingsRow(title: String(localized: "大小上限", table: "Settings")) {
                        if (1...2048).contains(prefs.maxSizeMB) {
                            WaylineCommittedNumber(title: String(localized: "大小上限", table: "Settings"), value: binding(\.maxSizeMB), bounds: 1...2048, unit: "MB")
                        } else {
                            Text("\(prefs.maxSizeMB) MB").monospacedDigit()
                            Button("恢复默认") { binding(\.maxSizeMB).wrappedValue = AdvancedSettings().maxSizeMB }
                                .buttonStyle(.waylineGhost).controlSize(.small)
                        }
                    }.setting(.limit)
                }
                Divider()
                toggle(String(localized: "记录连接历史", table: "Settings"), \.recordConnections).setting(.records)
                note(String(localized: "开启后保存应用事件、原因代码和匿名关联标识，可在日志页查看磁盘历史。关闭后保留已有文件。内核和系统服务事件不写入磁盘。", table: "Settings"))
                if let issue = session.logs.disk?.issue { note(issue) }
            }.disabled(store.loadError != nil)
            WaylineSettingsSection(String(localized: "本地诊断", table: "Settings"), symbol: "stethoscope", spacing: theme.metrics.small) {
                Text(session.overview.runtimeNotice + " · " + (session.overview.local?.capture?.service ?? String(localized: "隔离环境", table: "Settings")))
                DiagnosticsPanel(feedback: session.feedback, check: diagnose, canExport: files != nil) { report in
                    let state = session.overview.runtimeNotice + " · " + (session.overview.local?.capture?.service ?? String(localized: "隔离环境", table: "Settings"))
                    do { try export(Data((report.redacted + String(localized: "\n导出时状态 · ", table: "Settings") + state).utf8), name: "Wayline-diagnostics.txt", type: .plainText) }
                    catch { session.log(.reportExportFailed); self.result = .init(String(localized: "报告导出失败，请选择数据目录以外的可写位置。", table: "Settings"), .error) }
                }
            }.setting(.diagnostics)
                .onChange(of: session.feedback.report?.date) { _, date in
                    if date != nil { session.navigation.show(.diagnostics) }
                }
        }
    }

    private func diagnose() {
        Task {
            let earlier = session.feedback.report
            guard await session.feedback.inspect(engine: session.overview.statusTitle),
                  let report = session.feedback.report else { return }
            session.logs.withOperation {
                let errors = report.logReasons(.error)
                let warnings = report.logReasons(.warning).filter { !errors.contains($0) }
                if let earlier, earlier.input.scope == report.input.scope {
                    let oldErrors = earlier.logReasons(.error)
                    let oldWarnings = earlier.logReasons(.warning).filter { !oldErrors.contains($0) }
                    for reason in oldErrors + oldWarnings where !errors.contains(reason) && !warnings.contains(reason) {
                        session.log(.diagnosticsRecovered, reason: reason)
                    }
                }
                for reason in errors { session.log(.diagnosticsFailed, reason: reason) }
                for reason in warnings { session.log(.diagnosticsWarning, reason: reason) }
                if errors.isEmpty && warnings.isEmpty { session.log(.diagnosticsChecked) }
            }
        }
    }

    private var storage: some View {
        Group {
            WaylineSettingsSection(String(localized: "应用数据", table: "Settings"), symbol: "internaldrive", spacing: theme.metrics.small) {
                WaylineSettingsRow(title: String(localized: "数据占用", table: "Settings")) {
                    Text(usage.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                }
                if let files {
                    note(files.root.path)
                    HStack {
                        Button(String(localized: "打开数据目录", table: "Settings")) {
                            do {
                                try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
                                if !NSWorkspace.shared.open(files.root) { self.result = .init(String(localized: "无法打开数据目录。", table: "Settings"), .error) }
                            } catch { self.result = .init(String(localized: "无法创建数据目录。", table: "Settings"), .error) }
                        }.buttonStyle(.waylineSecondary).controlSize(.regular)
                        Button("刷新", systemImage: "arrow.clockwise") { refresh() }
                            .buttonStyle(.waylineSecondary).controlSize(.regular)
                    }
                } else { note(String(localized: "预览使用独立的内存数据。", table: "Settings")) }
            }.setting(.storage)
            WaylineSettingsSection("缓存与记录", symbol: "trash", spacing: theme.metrics.small) {
                ForEach([MaintenanceAction.delays, .traffic, .logs]) { item in
                    Button(item.localizedTitle) { action = item }.disabled(item == .logs && files == nil)
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                        .setting(item == .logs ? .logs : item == .traffic ? .traffic : .delays)
                }
                note(String(localized: "没有持久化的 DNS 缓存或连接记录。清理不会删除配置来源、覆写、收藏或凭据。", table: "Settings"))
            }
            WaylineSettingsSection("重置", symbol: "arrow.counterclockwise", spacing: theme.metrics.small) {
                Button("重置全局设置", role: .destructive) { action = .reset }
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                    .disabled(session.blocksRestore).setting(.reset)
                if let notice = session.restoreDraftNotice { note(notice) }
                else { note(resetDetail) }
            }
        }.onAppear { refresh() }
    }

    private func refresh() {
        guard let files else { return }
        Task { usage = await Task.detached(priority: .utility) { files.usage() }.value }
    }

    private func perform(_ item: MaintenanceAction) {
        switch item {
        case .logs:
            Task {
                do {
                    try await session.logs.disk?.clear()
                    refresh()
                    self.result = .init(String(localized: "已清除磁盘上的应用日志。", table: "Settings"), .success)
                } catch { self.result = .init(String(localized: "无法清除应用日志。", table: "Settings"), .error) }
            }
            return
        case .traffic:
            session.overview.trafficClearedAt = .now
            session.log(.trafficCleared)
        case .delays:
            session.overview.nodes.clearDelays()
            session.log(.delaysCleared)
        case .reset:
            guard !session.blocksRestore else { return }
            let saved = session.logs.withOperation {
                guard store.replaceSettings(AppSettings()) else { return false }
                session.refreshEditors()
                session.log(.settingsReset)
                return true
            }
            guard saved else { return }
        }
        self.result = .init(item.localizedTitle + String(localized: "完成。", table: "Settings"), .success)
    }

    private func export(_ bytes: Data, name: String, type: UTType) throws {
        guard let files else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try files.checkExport(url)
        try bytes.write(to: url, options: .atomic)
        session.log(type == .json ? .settingsExported : .reportExported)
        self.result = .init(String(localized: "文件已导出。", table: "Settings"), .success)
    }

    private func exportSettings() {
        guard store.loadError == nil, store.issues.isEmpty else { return }
        do {
            let bytes = try SettingsArchive(settings: store.settings).plainSettings()
            try export(bytes, name: "Wayline-settings.json", type: .json)
        } catch CocoaError.fileReadTooLarge {
            session.log(.exportFailed)
            self.result = .init(String(localized: "设置超过 4 MB，请减少自定义列表内容后重试。", table: "Settings"), .error)
        } catch {
            session.log(.exportFailed)
            self.result = .init(String(localized: "无法验证或写入设置，请检查参数并选择数据目录以外的可写位置。", table: "Settings"), .error)
        }
    }

    private var backup: some View {
        Group {
            WaylineSettingsSection(String(localized: "全局设置", table: "Settings"), symbol: "slider.horizontal.3", spacing: theme.metrics.small) {
                note(String(localized: "JSON 包含已保存的应用和网络偏好，可能含自定义域名和地址。不会导出认证凭据、配置来源和系统登录项状态。", table: "Settings"))
                HStack {
                    Button(String(localized: "导出设置", table: "Settings")) {
                        if session.drafts.changed.isEmpty { exportSettings() } else { confirmExport = true }
                    }.disabled(store.loadError != nil || !store.issues.isEmpty).setting(.exportSettings)
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                    Button("导入设置") { transfer = .plain }.disabled(session.blocksRestore).setting(.importSettings)
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                    Button("恢复上一版") { transfer = .previous }.buttonStyle(.waylineSecondary).controlSize(.regular)
                        .disabled(session.blocksRestore || !hasBackup).setting(.previous)
                }
                switch previous {
                case .missing: note(String(localized: "暂无上一版设置。", table: "Settings"))
                case .invalid: note(String(localized: "上一版设置无法读取或未通过校验，请选择其他恢复方式。", table: "Settings"))
                case .valid(let date):
                    note(String(localized: "上一版有效设置 · ", table: "Settings") + date.formatted(date: .abbreviated, time: .shortened))
                }
                if store.canRecover {
                    Button("重置全局设置", role: .destructive) { action = .reset }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                        .disabled(session.blocksRestore)
                }
            }
            WaylineSettingsSection(String(localized: "加密备份", table: "Settings"), symbol: "lock.shield", spacing: theme.metrics.small) {
                note(String(localized: "可选择加入运行选择与收藏、配置来源及覆写、代理认证。使用密码加密，忘记密码将无法恢复。", table: "Settings"))
                HStack {
                    Button("创建加密备份") { transfer = .create }.disabled(store.loadError != nil || !store.issues.isEmpty).setting(.backup)
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                    Button("从备份恢复") { transfer = .restore }.disabled(session.blocksRestore).setting(.restore)
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }
                note(String(localized: "恢复会替换全局设置，只补回缺失的配置来源。恢复的来源默认暂停自动更新。", table: "Settings"))
            }
            if let notice = session.restoreDraftNotice { note(notice) }
        }
        .disabled(files == nil)
        .task(id: store.settings) {
            guard let files else { return }
            let status = await Task.detached(priority: .utility) { files.previousStatus() }.value
            if !Task.isCancelled { previous = status }
        }
    }
}

private extension AdvancedSettings.Level {
    var displayTitle: String {
        switch self {
        case .debug: String(localized: "调试")
        case .info: String(localized: "信息")
        case .warning: String(localized: "警告")
        case .error: String(localized: "错误")
        case .silent: String(localized: "静默", table: "Settings")
        }
    }
}
