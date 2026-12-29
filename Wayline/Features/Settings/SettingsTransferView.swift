import SwiftUI
import WaylineApplication
import WaylinePersistence
import WaylineDomain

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
    case create = "创建数据备份", restore = "从备份恢复", previous = "恢复上一版"
    var id: Self { self }
}

struct SettingsTransferView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let session: AppSession
    let files: MaintenanceFiles
    let mode: TransferMode
    var onRestored: (() -> Void)? = nil
    @ViewState private var password = ""
    @ViewState private var confirmation = ""
    @ViewState private var includeState = true
    @ViewState private var includeSources = true
    @ViewState private var includeSettings = true
    @ViewState private var protect = false
    @ViewState private var locked: Data?
    @ViewState private var filename = ""
    @ViewState private var size = ""
    @ViewState private var replace = false
    @ViewState private var pending: SettingsArchive?
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var conflict: SettingsStore.WriteFailure?
    @ViewState private var success: String?
    @ViewState private var missingServices: [String] = []
    private var store: SettingsStore { session.overview.settings }
    private var legacyJSON: Bool { mode == .restore && pending != nil && pending?.created == nil && !protect }
    private var encrypted: Bool { mode == .create ? protect : locked != nil }
    private var count: Int { [includeSettings, includeSources, includeState].filter { $0 }.count }
    private var running: Bool { store.proxyRunning || session.dns.switchedOn || session.dns.busy }
    private var existing: Bool {
        let personal = session.overview.personal.value
        return !session.subscriptions.items.isEmpty || !personal.outlets.isEmpty || !personal.groups.isEmpty ||
            !personal.rules.isEmpty || !session.overview.nodes.favorites.isEmpty || store.settings.proxy.credentialID != nil
    }

    private var blocked: Bool {
        session.blocksRestore || (mode == .restore && running) || (pending?.containsPersonal == true && session.overview.personal.busy) || (pending?.hasResources == true && session.sourcesBusy)
            || (pending?.containsFavorites == true && !session.overview.nodes.ready)
    }

    private var primary: String {
        if success != nil { return String(localized: "完成") }
        if pending != nil { return String(localized: "确认恢复", table: "Settings") }
        if mode == .previous { return String(localized: "读取上一版", table: "Settings") }
        if locked != nil { return String(localized: "解锁备份", table: "Settings") }
        return mode == .create ? String(localized: "选择保存位置…", table: "Settings") : String(localized: "选择文件…")
    }

    private var canSubmit: Bool {
        if success != nil { return true }
        if pending != nil { return !blocked }
        if mode == .create {
            if count == 0 { return false }
            if includeSettings, store.settings.proxy.credentialID != nil, store.credentialStatus != .valid { return false }
        }
        return !encrypted || (password.count >= 8 && password.utf8.count <= 1024 && (mode != .create || confirmation == password))
    }

    private func submit() {
        guard !busy, canSubmit else { return }
        if success != nil { dismiss() }
        else if pending != nil { apply() }
        else { begin() }
    }

    var body: some View {
        FrostDialog(size: .standard, title: mode.localizedTitle, subtitle: "",
                    symbol: mode == .create ? "archivebox" : "arrow.counterclockwise",
                    error: error, busy: busy, destructive: pending != nil && (mode != .restore || replace), enabled: canSubmit,
                    cancel: success == nil ? { dismiss() } : nil, primary: primary, submit: submit) {
            if let success {
                Label(success, systemImage: "checkmark.circle").foregroundStyle(theme.colors.success)
                if !missingServices.isEmpty {
                    Text("以下规则缺少服务数据，已保留服务引用。", tableName: "Settings")
                        .foregroundStyle(theme.colors.warning)
                    Text(verbatim: missingServices.joined(separator: "\n")).textSelection(.enabled)
                }
                if mode != .create && store.needsCredentialCleanup {
                    Text("本机仍有未使用的代理凭据，可在本地代理中重试清理。", tableName: "Settings")
                        .foregroundStyle(theme.colors.warning)
                }
            } else if let pending, pending.created != nil {
                preview(pending)
            } else if let pending {
                DialogSection {
                    if legacyJSON {
                        Label(filename, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
                        Text("旧版设置文件仅包含全局设置，不会更改 DNS、订阅、个人资源或收藏。", tableName: "Settings")
                    }
                    Text("将替换已保存的全局设置，保留当前系统登录项。", tableName: "Settings")
                    if pending.state != nil { Text(String(localized: "替换运行选择", table: "Settings") + (pending.containsFavorites ? String(localized: "和收藏。", table: "Settings") : "。")) }
                    if pending.login != nil { Text("替换本机保存的代理认证。", tableName: "Settings") }
                    if pending.login == nil, !store.canRecover, store.settings.proxy.credentialID != nil {
                        Text("保留本机代理认证。", tableName: "Settings")
                        if store.credentialStatus.problem != nil {
                            Text("此文件不含认证，无法修复本机凭据问题。", tableName: "Settings").foregroundStyle(theme.colors.warning)
                        }
                    }
                    if pending.containsPersonal {
                        restoreModePicker
                        if replace {
                            Text("将替换本机的个人代理、代理链、策略组和分流规则。备份未包含拦截名单时，将恢复为启用的空名单。", tableName: "Settings")
                                .foregroundStyle(theme.colors.warning)
                        } else {
                            Text("合并个人代理、代理链、策略组和分流规则，同 ID 保留本机项目。", tableName: "Settings")
                        }
                        ruleWarnings(pending)
                    }
                    if pending.sourceCount > 0 {
                        Text("备份含 \(pending.sourceCount) 个配置来源，仅添加缺失项，并暂停新增项的自动更新。", tableName: "Settings")
                    }
                    if blocked {
                        Text("请先处理草稿，或等待备份涉及的数据加载完成。", tableName: "Settings").foregroundStyle(theme.colors.warning)
                        if running && mode == .restore {
                            Text("请先停止代理和 DNS。", tableName: "Settings").foregroundStyle(theme.colors.warning)
                        }
                    }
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
                    options
                } else if mode == .restore {
                    if locked != nil {
                        Label(filename, systemImage: "lock.doc").lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("选择 Wayline 备份文件或旧版全局设置 JSON 文件。", tableName: "Settings")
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
                            WaylineFormField(title: String(localized: "再次输入密码", table: "Settings")) {
                                WaylineTextField(title: String(localized: "再次输入密码", table: "Settings"), text: $confirmation,
                                                 kind: .secure(revealable: false),
                                                 issue: mismatch ? String(localized: "两次输入的密码不一致。", table: "Settings") : nil)
                            }
                        }
                    }
                    Text("备份使用 AES-GCM 加密。密码不会保存。", tableName: "Settings")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                } else if mode == .previous {
                    Text("读取 settings.json.bak。它仅保留上次保存前的全局设置，不会恢复旧凭据。", tableName: "Settings")
                }
            }
        }
        .task { await store.refreshCredentials() }
        .settingsStorageAlert(conflict) { conflict = nil }
    }

    private func option(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(theme.fonts.compactBody).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.waylineCheckbox()
    }

    @ViewBuilder private var options: some View {
        DialogSection {
            HStack {
                Toggle(String(localized: "全选", table: "Settings"), isOn: Binding(
                    get: { count == 3 }, set: { includeSettings = $0; includeSources = $0; includeState = $0 }
                )).waylineCheckbox()
                Spacer()
                Text("已选 \(count) 项", tableName: "Settings").foregroundStyle(.secondary)
            }
            Divider()
            option(String(localized: "应用与网络设置", table: "Settings"),
                   String(localized: "全局设置、DNS、Hosts 和本地代理认证", table: "Settings"), $includeSettings)
            option(String(localized: "配置与个人资源", table: "Settings"),
                   String(localized: "订阅、本地配置、个人代理、代理链、策略组和分流规则", table: "Settings"), $includeSources)
            option(String(localized: "运行选择与收藏", table: "Settings"),
                   String(localized: "当前配置、策略组选择和收藏的节点", table: "Settings"), $includeState)
            if !includeSources && (includeState || includeSettings) {
                Text("换机时建议同时选择配置与个人资源，以保留节点和规则引用。", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.warning)
            }
            if !session.drafts.changed.isEmpty {
                Text("本次备份不包含未保存的更改。", tableName: "Settings")
            }
            if includeSettings, let problem = store.credentialStatus.problem {
                Text(problem).foregroundStyle(theme.colors.warning)
                Button(String(localized: "重试验证", table: "Settings")) { error = nil; store.retryCredentials() }
            }
        }
        DialogSection {
            HStack {
                Text("使用密码加密", tableName: "Settings").fontWeight(.medium)
                Spacer()
                Toggle(String(localized: "使用密码加密", table: "Settings"), isOn: $protect).waylineSwitch().labelsHidden()
            }
            if !protect {
                Label(String(localized: "备份未加密，能打开文件的人可以查看其中的订阅地址、密码和私钥。", table: "Settings"),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(theme.colors.warning).font(theme.fonts.compactBody)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func category(_ title: String) -> some View {
        Label {
            Text(title).fontWeight(.medium)
        } icon: {
            Image(systemName: "checkmark.square.fill").foregroundStyle(theme.colors.accent)
        }
    }

    private var restoreModePicker: some View {
        Picker("", selection: $replace) {
            Text("合并恢复", tableName: "Settings").tag(false)
            Text("覆盖恢复", tableName: "Settings").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
    }

    @ViewBuilder private func ruleWarnings(_ archive: SettingsArchive) -> some View {
        let current = session.overview.personal.value
        if !replace && archive.keepsDifferentBlocklist(current) {
            Text("拦截名单有差异。合并将保留本机名单和开关，不导入备份名单。", tableName: "Settings")
                .foregroundStyle(theme.colors.warning)
        }
        if archive.usesServices {
            if !replace && !current.isInitialRuleSet {
                Text("合并优先使用本机服务库，导入规则的匹配范围可能变化。", tableName: "Settings")
            } else if !archive.missingServices.isEmpty {
                Text("备份缺少部分服务数据。使用本机数据补齐时，匹配范围可能变化。", tableName: "Settings")
            }
            let missing = archive.unresolvedServices(current)
            if !missing.isEmpty {
                Text("以下规则缺少服务数据，已保留服务引用。", tableName: "Settings")
                    .foregroundStyle(theme.colors.warning)
                Text(verbatim: missing.joined(separator: "\n")).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func preview(_ archive: SettingsArchive) -> some View {
        DialogSection {
            Label(filename, systemImage: "doc.zipper").lineLimit(1).truncationMode(.middle)
            HStack {
                if let date = archive.created { Text(date.formatted()) }
                Text(size)
                Text(protect ? String(localized: "已加密", table: "Settings") : String(localized: "未加密", table: "Settings"))
            }.foregroundStyle(.secondary).font(theme.fonts.compactBody)
        }
        DialogSection {
            Text("将恢复以下数据", tableName: "Settings").fontWeight(.semibold)
            Divider()
            if archive.hasSettings {
                category(String(localized: "应用与网络设置", table: "Settings"))
                Text("全局设置、DNS 和 Hosts", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary).padding(.leading, 22)
                if archive.login != nil { Text("替换本机保存的代理认证。", tableName: "Settings") }
                else if store.settings.proxy.credentialID != nil {
                    Text(replace ? String(localized: "将移除本机代理认证。", table: "Settings") :
                            String(localized: "保留本机代理认证。", table: "Settings"))
                }
                if archive.settings.proxy.allowLan {
                    Text("导入的设置允许局域网连接。", tableName: "Settings").foregroundStyle(theme.colors.warning)
                }
            }
            if archive.hasResources {
                category(String(localized: "配置与个人资源", table: "Settings"))
                Text("\(archive.sourceCount - archive.localCount) 个订阅、\(archive.localCount) 个本地配置、\(archive.proxyCount) 个个人代理", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary).padding(.leading, 22)
                Text("\(archive.chainCount) 条代理链、\(archive.groupCount) 个策略组、\(archive.ruleCount) 条分流规则", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary).padding(.leading, 22)
            }
            if archive.state != nil {
                category(String(localized: "运行选择与收藏", table: "Settings"))
                Text("当前配置、策略组选择和 \(archive.favoriteCount) 个收藏节点", tableName: "Settings")
                    .font(theme.fonts.compactBody).foregroundStyle(.secondary).padding(.leading, 22)
            }
        }
        let hasLocalRules = archive.containsPersonal && !session.overview.personal.value.isInitialRuleSet
        if hasLocalRules || (existing && (archive.hasResources || archive.containsFavorites || store.settings.proxy.credentialID != nil)) {
            restoreModePicker
            Text(replace ? String(localized: "所选范围内的本机数据将被替换，包括备份中没有的项目。", table: "Settings") :
                String(localized: "合并来源、个人资源和收藏，同 ID 保留本机项目。备份中的设置和运行选择将覆盖本机值。", table: "Settings"))
                .font(theme.fonts.compactBody).fixedSize(horizontal: false, vertical: true)
        }
        ruleWarnings(archive)
        Label(String(localized: "备份校验通过", table: "Settings"), systemImage: "checkmark.circle.fill")
            .foregroundStyle(theme.colors.success)
        Text("恢复后不会自动接管网络。请检查网卡、端口和应用路径。", tableName: "Settings").foregroundStyle(.secondary)
        if running {
            Text("请先停止代理和 DNS。", tableName: "Settings").foregroundStyle(theme.colors.warning)
        } else if blocked {
            Text("请先处理草稿，或等待备份涉及的数据加载完成。", tableName: "Settings").foregroundStyle(theme.colors.warning)
        }
    }

    private func begin() {
        error = nil
        if mode == .previous {
            do { pending = try files.previousSettings() }
            catch { session.log(.restoreFailed); self.error = String(localized: "没有可读取的上一版设置。", table: "Settings") }
            return
        }

        if let locked {
            busy = true
            Task {
                defer { busy = false }
                do {
                    pending = try await Task.detached { [password] in
                        try SettingsArchive.readBackup(locked, password: password)
                    }.value
                    self.locked = nil
                    password = ""
                } catch {
                    self.error = String(localized: "密码错误、文件损坏或备份版本不兼容。", table: "Settings")
                }
            }
            return
        }
        let url: URL
        if mode == .create {
            let panel = NSSavePanel()
            let day = Date.now.ISO8601Format(.iso8601.year().month().day())
            panel.nameFieldStringValue = "Wayline-\(day)." + (protect ? "wlbackup" : "zip")
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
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
                    guard !includeSettings || (store.issues.isEmpty && store.loadError == nil) else {
                        error = String(localized: "请先修复并保存无效参数。", table: "Settings")
                        return
                    }
                    try files.checkExport(url)
                    guard !includeSources || (!session.sourcesBusy && !session.overview.personal.busy) else {
                        error = String(localized: "来源正在更新或不可读取，请稍后重试。", table: "Settings")
                        return
                    }
                    guard !includeState || (store.stateReadable && session.overview.nodes.ready) else {
                        error = String(localized: "运行选择或收藏尚未正常读取，请检查数据或取消勾选此项。", table: "Settings")
                        return
                    }
                    let settings = includeSettings ? store.settings : nil
                    let state = includeState ? store.state : nil
                    let login = includeSettings ? try store.login() : nil
                    let key = protect ? password : nil
                    missingServices = try await Task.detached(priority: .userInitiated) { [includeSources, files] in
                        let archive = try files.dataBackup(settings: settings, state: state, login: login, includeSources: includeSources)
                        try files.writeBackup(archive, password: key, to: url)
                        return archive.missingServices
                    }.value
                    session.log(.backupSaved)
                    success = String(localized: "数据备份已保存。", table: "Settings")
                } else {
                    let bytes = try await Task.detached(priority: .userInitiated) {
                        try SettingsArchive.readBackupFile(url)
                    }.value
                    filename = url.lastPathComponent
                    size = ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file)
                    if SettingsArchive.requiresPassword(bytes) {
                        locked = bytes
                        protect = true
                    } else {
                        pending = try await Task.detached {
                            try SettingsArchive.readBackup(bytes)
                        }.value
                    }
                }
                password = ""
                confirmation = ""
            } catch is SourceIssue where mode == .create {
                self.error = String(localized: "未写入备份。请检查配置来源、节点引用和个人资源是否完整。", table: "Settings")
            } catch is CredentialFailure {
                self.error = String(localized: "未写入备份。请修复本地代理认证或取消选择应用与网络设置。", table: "Settings")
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
        let start: ApplicationEvent = legacyJSON ? .importStarted : mode == .previous ? .previousStarted : .restoreStarted
        session.log(start)
        do {
            _ = try files.restore(pending, store: store, mode: replace ? .replace : .merge)
            if pending.dns != nil { session.dns.readSettings() }
            session.refreshEditors()
            session.log(legacyJSON ? .settingsImported : mode == .previous ? .previousRestored : .backupRestored)
            if pending.hasResources { session.subscriptions.reload() }
            if pending.containsPersonal {
                session.overview.serviceLibrary?.restored()
                session.overview.personal.reload()
            }
            if pending.containsFavorites { Task { await session.overview.nodes.reloadFavorites() } }
            success = mode == .restore && !legacyJSON ? String(localized: "数据已恢复。", table: "Settings") : String(localized: "已恢复设置。", table: "Settings")
            onRestored?()
            self.pending = nil
            error = nil
        } catch MaintenanceFiles.RestoreFailure.incompatibleResources {
            session.log(.restoreFailed)
            self.error = String(localized: "合并后存在资源冲突或失效引用，未更改本机数据。请检查来源、代理链和策略组。", table: "Settings")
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
