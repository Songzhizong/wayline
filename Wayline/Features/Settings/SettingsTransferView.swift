import SwiftUI
import WaylineApplication
import WaylinePersistence
import WaylineDomain
import UniformTypeIdentifiers

extension AppSession {
    var sourcesBusy: Bool {
        subscriptions.loadFailed || !subscriptions.busy.isEmpty || subscriptions.importing || subscriptions.editing != nil
    }

    var restoreDraftNotice: String? {
        let pages = drafts.changed.map(\.localizedTitle)
        guard !pages.isEmpty else { return nil }
        return pages.joined(separator: "、") + String(localized: "有未保存的更改。请先保存或放弃更改。", table: "Settings")
    }

    var blocksRestore: Bool {
        !drafts.changed.isEmpty || (overview.settings.loadError != nil && !overview.settings.canRecover)
    }

    func refreshEditors() {
        drafts.discard()
        menuStatus.updateTimer()
    }
}

enum TransferMode: String, Identifiable {
    case create = "创建加密备份", restore = "从备份恢复", plain = "导入设置", previous = "恢复上一版"
    var id: Self { self }
}

struct SettingsTransferView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let session: AppSession
    let files: MaintenanceFiles
    let mode: TransferMode
    @ViewState private var password = ""
    @ViewState private var confirmation = ""
    @ViewState private var includeState = true
    @ViewState private var includeSources = false
    @ViewState private var includeLogin = false
    @ViewState private var pending: SettingsArchive?
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var conflict: SettingsStore.WriteFailure?
    @ViewState private var success: String?
    private var store: SettingsStore { session.overview.settings }
    private var encrypted: Bool { mode == .create || mode == .restore }

    private var blocked: Bool {
        session.blocksRestore || (pending?.containsPersonal == true && session.overview.personal.busy) || ((pending?.sourceCount ?? 0) > 0 && session.sourcesBusy)
            || (pending?.containsFavorites == true && !session.overview.nodes.ready)
    }

    private var primary: String {
        if success != nil { return String(localized: "完成") }
        if pending != nil { return String(localized: "确认恢复", table: "Settings") }
        if mode == .previous { return String(localized: "读取上一版", table: "Settings") }
        return mode == .create ? String(localized: "选择保存位置…", table: "Settings") : String(localized: "选择文件…")
    }

    private var canSubmit: Bool {
        if success != nil { return true }
        if pending != nil { return !blocked }
        if includeLogin && store.credentialStatus != .valid { return false }
        return !encrypted || (password.count >= 8 && (mode != .create || confirmation == password))
    }

    private func submit() {
        guard !busy, canSubmit else { return }
        if success != nil { dismiss() }
        else if pending != nil { apply() }
        else { begin() }
    }

    var body: some View {
        FrostDialog(size: .standard, title: mode.localizedTitle, subtitle: "",
                    symbol: mode == .create ? "lock.shield" : "arrow.counterclockwise",
                    error: error, busy: busy, destructive: pending != nil, enabled: canSubmit,
                    cancel: success == nil ? { dismiss() } : nil, primary: primary, submit: submit) {
            if let success {
                Label(success, systemImage: "checkmark.circle").foregroundStyle(theme.colors.success)
                if mode != .create && store.needsCredentialCleanup {
                    Text("本机仍有未使用的代理凭据，可在本地代理中重试清理。", tableName: "Settings")
                        .foregroundStyle(theme.colors.warning)
                }
            } else if let pending {
                DialogSection {
                    Text("将替换已保存的全局设置，保留当前系统登录项。", tableName: "Settings")
                    if pending.state != nil { Text(String(localized: "替换运行选择", table: "Settings") + (pending.containsFavorites ? String(localized: "和收藏。", table: "Settings") : "。")) }
                    if pending.login != nil { Text("替换本机保存的代理认证。", tableName: "Settings") }
                    if pending.login == nil, !store.canRecover, store.settings.proxy.credentialID != nil {
                        Text("保留本机代理认证。", tableName: "Settings")
                        if store.credentialStatus.problem != nil {
                            Text("此文件不含认证，无法修复本机凭据问题。", tableName: "Settings").foregroundStyle(theme.colors.warning)
                        }
                    }
                    if pending.containsPersonal { Text("将替换本机的个人代理、代理链、个人策略组和个人规则。", tableName: "Settings").foregroundStyle(theme.colors.warning) }
                    if pending.sourceCount > 0 {
                        Text("备份含 \(pending.sourceCount) 个配置来源，仅添加缺失项，并暂停新增项的自动更新。", tableName: "Settings")
                    }
                    if blocked { Text("请先处理草稿，或等待备份涉及的数据加载完成。", tableName: "Settings").foregroundStyle(theme.colors.warning) }
                    if store.canRecover && pending.login == nil {
                        Text("原文件已损坏，无法关联旧认证。恢复后请重新设置代理认证。", tableName: "Settings")
                            .foregroundStyle(theme.colors.warning)
                    }
                    if pending.settings.proxy.allowLan {
                        Text("导入的设置允许局域网连接。", tableName: "Settings").foregroundStyle(theme.colors.warning)
                    }
                }
                Text("请仅恢复可信文件。确认后立即保存。", tableName: "Settings").foregroundStyle(.secondary)
            } else {
                if mode == .create {
                    DialogSection {
                        Text("始终包含已保存的全局设置。", tableName: "Settings").foregroundStyle(.secondary)
                        if !session.drafts.changed.isEmpty {
                            Label(String(localized: "本次备份不包含未保存的更改。", table: "Settings"), systemImage: "info.circle")
                        }
                        Toggle(String(localized: "运行选择与收藏", table: "Settings"), isOn: $includeState).waylineCheckbox()
                        Toggle(String(localized: "配置、个人代理、个人规则及相关密钥", table: "Settings"), isOn: $includeSources).waylineCheckbox()
                        Toggle(String(localized: "代理用户名和密码", table: "Settings"), isOn: $includeLogin).waylineCheckbox()
                            .disabled(!includeLogin && store.credentialStatus != .valid)
                        if store.credentialStatus == .unchecked {
                            Text("正在验证代理凭据…", tableName: "Settings").foregroundStyle(.secondary)
                        } else if let problem = store.credentialStatus.problem {
                            Text(problem).foregroundStyle(theme.colors.warning)
                            Button(String(localized: "重试验证", table: "Settings")) { error = nil; store.retryCredentials() }
                                .buttonStyle(.waylineSecondary).controlSize(.small)
                        }
                    }
                }
                if encrypted {
                    DialogSection {
                        WaylineFormField(title: String(localized: "备份密码", table: "Settings")) {
                            WaylineTextField(title: String(localized: "备份密码", table: "Settings"), text: $password, prompt: String(localized: "至少 8 个字符", table: "Settings"),
                                             kind: .secure(revealable: false))
                        }
                        if mode == .create {
                            let mismatch = !confirmation.isEmpty && confirmation != password
                            WaylineFormField(title: String(localized: "再次输入密码", table: "Settings"), error: mismatch ? String(localized: "两次输入的密码不一致。", table: "Settings") : nil) {
                                WaylineTextField(title: String(localized: "再次输入密码", table: "Settings"), text: $confirmation,
                                                 kind: .secure(revealable: false), invalid: mismatch)
                            }
                        }
                    }
                    Text("备份使用 AES-GCM 加密。密码不会保存。", tableName: "Settings")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                } else if mode == .previous {
                    Text("读取 settings.json.bak。它仅保留上次保存前的全局设置，不会恢复旧凭据。", tableName: "Settings")
                } else {
                    Text("选择 Wayline 导出的 JSON 文件。文件不包含代理认证或配置来源。", tableName: "Settings")
                }
            }
        }
        .task { await store.refreshCredentials() }
        .settingsStorageAlert(conflict) { conflict = nil }
    }

    private func begin() {
        error = nil
        if mode == .previous {
            do { pending = try files.previousSettings() }
            catch { session.log(.restoreFailed); self.error = String(localized: "没有可读取的上一版设置。", table: "Settings") }
            return
        }

        let url: URL
        if mode == .create {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Wayline-\(Int(Date.now.timeIntervalSince1970)).waylinebackup"
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            if mode == .plain { panel.allowedContentTypes = [.json] }
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        }

        busy = true
        Task {
            defer {
                busy = false
                if error != nil { session.log(mode == .create ? .backupFailed : .restoreFailed) }
            }
            do {
                if mode == .create {
                    guard store.issues.isEmpty, store.loadError == nil else {
                        error = String(localized: "请先修复并保存无效参数。", table: "Settings")
                        return
                    }
                    try files.checkExport(url)
                    guard !includeSources || !session.sourcesBusy else {
                        error = String(localized: "来源正在更新或不可读取，请稍后重试。", table: "Settings")
                        return
                    }
                    guard !includeState || (store.stateReadable && session.overview.nodes.ready) else {
                        error = String(localized: "运行选择或收藏尚未正常读取，请检查数据或取消勾选此项。", table: "Settings")
                        return
                    }
                    let settings = store.settings
                    let state = includeState ? store.state : nil
                    let login = includeLogin ? try store.login() : nil
                    if includeLogin && login == nil { throw ProxyError.unavailable }
                    try await Task.detached(priority: .userInitiated) { [password, includeSources, files] in
                        let archive = try files.snapshot(settings, state: state, login: login, includeSources: includeSources)
                        let bytes = try archive.encrypted(password: password)
                        try bytes.write(to: url, options: .atomic)
                    }.value
                    session.log(.backupSaved)
                    success = String(localized: "加密备份已保存。", table: "Settings")
                } else {
                    pending = try await Task.detached(priority: .userInitiated) { [password, encrypted] in
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        let limit = encrypted ? SettingsArchive.limit : SettingsArchive.plainLimit
                        guard let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit else {
                            throw CocoaError(.fileReadTooLarge)
                        }
                        return try encrypted ? SettingsArchive.decrypt(bytes, password: password)
                                             : SettingsArchive.readSettings(bytes)
                    }.value
                }
                password = ""
                confirmation = ""
            } catch is CredentialFailure {
                self.error = String(localized: "未写入备份。请修复代理凭据或取消勾选代理用户名和密码。", table: "Settings")
            } catch ProxyError.unavailable {
                self.error = String(localized: "无法读取代理认证，请检查凭据文件权限，或取消勾选代理认证。", table: "Settings")
            } catch CocoaError.fileWriteOutOfSpace {
                self.error = String(localized: "备份超过 256 MB 或磁盘空间不足，请减少备份内容或检查可用空间。", table: "Settings")
            } catch {
                self.error = mode == .create ? String(localized: "未能验证或写入备份。请检查所选数据和文件权限，保存位置须在应用数据目录外。", table: "Settings") :
                    (encrypted ? String(localized: "密码错误、文件损坏或备份版本不兼容。", table: "Settings") : String(localized: "文件格式或设置参数无效。未更改当前设置。", table: "Settings"))
            }
        }
    }

    private func apply() {
        guard let pending, !blocked else { return }
        session.logs.withOperation { apply(pending) }
    }

    private func apply(_ pending: SettingsArchive) {
        let start: ApplicationEvent = mode == .restore ? .restoreStarted : mode == .previous ? .previousStarted : .importStarted
        session.log(start)
        do {
            let count = try files.restore(pending, store: store)
            session.refreshEditors()
            session.log(mode == .restore ? .backupRestored : mode == .previous ? .previousRestored : .settingsImported)
            if count > 0 { session.subscriptions.reload() }
            if pending.containsPersonal { session.overview.personal.reload() }
            if pending.containsFavorites { Task { await session.overview.nodes.reloadFavorites() } }
            success = count == 0 ? String(localized: "已恢复设置。", table: "Settings") : String(localized: "已恢复设置并添加 \(count) 个来源。", table: "Settings")
            self.pending = nil
            error = nil
        } catch MaintenanceFiles.RestoreFailure.incompleteRollback {
            session.log(.rollbackIncomplete)
            store.errorMessage = nil
            self.error = String(localized: "部分数据未能回滚。请检查数据目录和 Recovery 中保留的副本，再重试。", table: "Settings")
        } catch {
            session.log(.restoreFailed, reason: .classify(error))
            if let failure = store.storageFailure, failure.conflictingFile != nil {
                self.error = nil
                conflict = failure
            } else {
                self.error = store.errorMessage ?? String(localized: "无法完成恢复，请检查数据目录的访问权限。", table: "Settings")
            }
            store.errorMessage = nil
        }
    }
}
