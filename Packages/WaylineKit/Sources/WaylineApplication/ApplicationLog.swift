import Foundation
import WaylineDomain

/// The log vocabulary is closed. User input and raw errors never become messages.
public enum ApplicationEvent: String, Sendable, CaseIterable {
    case launched, terminated, preferencesSaved, settingsRestored, diagnosticsChecked
    case settingsReadFailed, settingsSaveFailed, settingsConflict, stateSaveFailed, startupInterrupted
    case diagnosticsWarning, diagnosticsFailed, credentialsFailed, loginFailed, favoritesSaved, favoritesFailed
    case compositionFailed, compositionRecovered, fallbackMissing, invalidRule, invalidExit, referenceCycle
    case generalSaved, appearanceSaved, listenersSaved, captureSaved, kernelSettingsSaved
    case backupSaved, backupFailed, restoreFailed, settingsExported, exportFailed
    case portBlocked, startupBlocked, profileChanged, modeChanged, proxyChanged
    case sourcesReadFailed, sourceAdded, sourceAddFailed, sourceRemoved, sourceEdit, sourceWriteFailed
    case sourceCleanupFailed, sourceBlocked, localCreated, localCopied, localImported, localReplaced
    case localImportFailed, localSaved, overridesSaved, editFailed
    case refreshStarted, scheduledRefreshStarted, updated, unchanged, updateFailed, scheduledUpdateFailed
    case rulesSaved, rulesFailed, rulesPaused, rulesResumed, libraryReadFailed, proxySaved, proxyFailed

    case startupReady, startupAuto, startupLocal, startupRestore, startupNoListener
    case startupNoRetention, previousExit, stateReadFailed, stateRecovered, stateTemporary
    case settingsReloaded, settingsRejected, settingsReset, settingsRepaired, settingsImported
    case previousRestored, backupRestored, restoreStarted, importStarted, previousStarted
    case restoreRolledBack, rollbackIncomplete, credentialsRestored, authEnabled, authDisabled
    case authUpdated, credentialCleanupFailed, credentialCleanupDone, diagnosticsRecovered, reportExported
    case reportExportFailed, logExported, logExportFailed, logReadFailed, logSkipped
    case logWriteFailed, logFull, logRecovered, logPruned, logCleared
    case logClearFailed, trafficCleared, delaysCleared, releaseCurrent, releaseAvailable
    case releaseFailed, globalChanged, ruleAdded, ruleDeleted, ruleEnabled
    case ruleDisabled, ruleChanged, ruleConditions, ruleExit, rulesReordered
    case serverAdded, serverEdited, serverRemoved, linkAdded, linkEdited
    case linkRebound, linkRemoved, chainAdded, chainEdited, chainRemoved
    case groupAdded, groupEdited, groupRemoved, catalogFailed, documentFailed
    case libraryRecovered, documentRecovered, catalogRecovered, sourcesReloaded, overridesBlocked, overridesRecovered
    case overridesOff, overridesOn, overridesCleared, updateSuperseded, updateCancelled
    case cacheRetained

    public var level: LogLevel {
        switch self {
        case .updateCancelled: .debug
        case .startupNoListener, .previousExit, .stateTemporary, .settingsRejected: .warning
        case .settingsReset, .settingsRepaired, .credentialCleanupFailed, .logSkipped: .warning
        case .logFull, .releaseFailed, .overridesBlocked, .overridesCleared: .warning
        case .updateSuperseded: .warning
        case .stateReadFailed, .restoreRolledBack, .reportExportFailed, .logExportFailed: .error
        case .logReadFailed, .logWriteFailed, .logClearFailed, .catalogFailed: .error
        case .documentFailed: .error
        case .rollbackIncomplete: .fatal
        case .refreshStarted, .scheduledRefreshStarted: .debug
        case .diagnosticsWarning, .startupInterrupted, .sourceCleanupFailed, .sourceBlocked, .rulesPaused: .warning
        case .credentialsFailed, .diagnosticsFailed, .loginFailed, .favoritesFailed,
             .compositionFailed, .fallbackMissing, .invalidRule, .invalidExit, .referenceCycle,
             .settingsReadFailed, .settingsSaveFailed, .settingsConflict, .stateSaveFailed,
             .backupFailed, .restoreFailed, .exportFailed, .portBlocked, .startupBlocked,
             .sourcesReadFailed, .sourceAddFailed, .sourceWriteFailed, .localImportFailed,
             .editFailed, .updateFailed, .scheduledUpdateFailed, .rulesFailed, .libraryReadFailed, .proxyFailed: .error
        default: .info
        }
    }

    public var category: LogCategory {
        switch self {
        case .ruleAdded, .ruleDeleted, .ruleEnabled, .ruleDisabled: .route
        case .ruleChanged, .ruleConditions, .ruleExit, .rulesReordered: .route
        case .globalChanged, .serverAdded, .serverEdited, .serverRemoved: .proxy
        case .linkAdded, .linkEdited, .linkRebound, .linkRemoved: .proxy
        case .chainAdded, .chainEdited, .chainRemoved, .groupAdded: .proxy
        case .groupEdited, .groupRemoved: .proxy
        case .catalogFailed, .documentFailed, .documentRecovered, .catalogRecovered: .configuration
        case .sourcesReloaded, .overridesBlocked, .overridesRecovered, .overridesOff: .configuration
        case .overridesOn, .overridesCleared: .configuration
        case .updateSuperseded, .updateCancelled, .cacheRetained: .subscription
        case .compositionFailed, .compositionRecovered, .fallbackMissing, .referenceCycle,
             .profileChanged, .sourcesReadFailed, .sourceRemoved, .sourceEdit, .sourceWriteFailed,
             .sourceCleanupFailed, .sourceBlocked, .localCreated, .localCopied, .localImported,
             .localReplaced, .localImportFailed, .localSaved, .overridesSaved, .editFailed: .configuration
        case .sourceAdded, .sourceAddFailed, .refreshStarted, .scheduledRefreshStarted,
             .updated, .unchanged, .updateFailed, .scheduledUpdateFailed: .subscription
        case .invalidRule, .modeChanged, .rulesSaved, .rulesFailed, .rulesPaused, .rulesResumed: .route
        case .libraryRecovered, .invalidExit, .favoritesFailed, .favoritesSaved, .proxyChanged, .libraryReadFailed, .proxySaved, .proxyFailed: .proxy
        case .captureSaved: .capture
        default: .system
        }
    }

    public var message: StaticString {
        switch self {
        case .startupReady: "启动条件已恢复，可重新尝试"
        case .startupAuto: "已按启动偏好请求自动运行"
        case .startupLocal: "已按启动偏好请求仅运行本地代理"
        case .startupRestore: "正在恢复上次运行选择"
        case .startupNoListener: "缺少本地监听端口，启动已暂停"
        case .startupNoRetention: "未启用本地保留，已跳过恢复"
        case .previousExit: "上次运行未正常退出"
        case .stateReadFailed: "无法读取运行状态，本次更改仅在会话中生效"
        case .stateRecovered: "运行状态存储已恢复"
        case .stateTemporary: "运行选择仅在本次会话生效"
        case .settingsReloaded: "已重新读取设置"
        case .settingsRejected: "设置草稿未通过保存校验"
        case .settingsReset: "已重置全局设置"
        case .settingsRepaired: "已归档损坏的设置并恢复"
        case .settingsImported: "已导入设置"
        case .previousRestored: "已恢复上一版设置"
        case .backupRestored: "数据备份恢复完成"
        case .restoreStarted: "开始恢复数据备份"
        case .importStarted: "开始导入设置"
        case .previousStarted: "开始恢复上一版设置"
        case .restoreRolledBack: "恢复失败，已回滚本次写入"
        case .rollbackIncomplete: "恢复失败，部分数据未回滚，请检查恢复副本"
        case .credentialsRestored: "局域网认证凭据验证已恢复"
        case .authEnabled: "已启用局域网认证"
        case .authDisabled: "已关闭局域网认证"
        case .authUpdated: "已更换局域网认证凭据"
        case .credentialCleanupFailed: "旧凭据尚未清理，请重试"
        case .credentialCleanupDone: "旧凭据清理完成"
        case .diagnosticsRecovered: "本地诊断问题已消除"
        case .reportExported: "已导出脱敏诊断报告"
        case .reportExportFailed: "诊断报告导出失败"
        case .logExported: "已导出脱敏日志"
        case .logExportFailed: "日志导出失败"
        case .logReadFailed: "无法读取磁盘日志"
        case .logSkipped: "磁盘日志包含无法识别的记录"
        case .logWriteFailed: "无法写入磁盘日志"
        case .logFull: "磁盘日志容量不足"
        case .logRecovered: "磁盘日志写入已恢复"
        case .logPruned: "已按保留策略清理应用日志"
        case .logCleared: "已清除磁盘日志"
        case .logClearFailed: "清除磁盘日志失败"
        case .trafficCleared: "已清除流量图历史"
        case .delaysCleared: "已清除测速缓存"
        case .releaseCurrent: "已检查应用更新，当前版本可用"
        case .releaseAvailable: "发现新版本"
        case .releaseFailed: "无法完成应用更新检查"
        case .globalChanged: "已更改全局出口选择"
        case .ruleAdded: "已新增分流规则"
        case .ruleDeleted: "已删除分流规则"
        case .ruleEnabled: "已启用分流规则"
        case .ruleDisabled: "已停用分流规则"
        case .ruleChanged: "已编辑分流规则"
        case .ruleConditions: "已更改分流规则匹配条件"
        case .ruleExit: "已更改分流规则出口"
        case .rulesReordered: "已调整分流规则顺序"
        case .serverAdded: "已新增个人服务器"
        case .serverEdited: "已修改个人服务器"
        case .serverRemoved: "已移除个人服务器"
        case .linkAdded: "已添加来源节点引用"
        case .linkEdited: "已修改来源节点引用"
        case .linkRebound: "已更换节点来源"
        case .linkRemoved: "已移除来源节点引用"
        case .chainAdded: "已新增代理链"
        case .chainEdited: "已修改代理链"
        case .chainRemoved: "已移除代理链"
        case .groupAdded: "已新增个人策略组"
        case .groupEdited: "已修改个人策略组"
        case .groupRemoved: "已移除个人策略组"
        case .catalogFailed: "无法读取配置目录"
        case .documentFailed: "无法读取配置内容"
        case .documentRecovered: "配置内容已恢复可读"
        case .catalogRecovered: "配置目录已恢复可读"
        case .sourcesReloaded: "已重新载入配置来源"
        case .overridesBlocked: "覆写合并受阻，请检查资源引用"
        case .overridesRecovered: "覆写合并已恢复"
        case .overridesOff: "已停用订阅覆写"
        case .overridesOn: "已启用订阅覆写"
        case .overridesCleared: "已清除订阅覆写"
        case .updateSuperseded: "来源版本已变更，未应用过期的更新结果"
        case .updateCancelled: "来源已移除，已取消进行中的更新"
        case .cacheRetained: "已保留原有配置缓存"
        case .diagnosticsWarning: "本地诊断发现警告"
        case .diagnosticsFailed: "本地诊断发现错误"
        case .credentialsFailed: "局域网认证凭据校验未通过"
        case .loginFailed: "登录项状态更新失败"
        case .favoritesSaved: "已更新代理收藏"
        case .favoritesFailed: "代理收藏读写失败"
        case .compositionFailed: "有效配置检查未通过，请检查来源及资源引用"
        case .compositionRecovered: "有效配置已恢复可用"
        case .fallbackMissing: "配置缺少默认兜底规则"
        case .invalidRule: "分流规则的条件或出口失效"
        case .invalidExit: "策略组或全局出口不可用"
        case .referenceCycle: "策略组、集合或代理链存在循环引用"
        case .launched: "Wayline 已启动"
        case .terminated: "Wayline 正常退出"
        case .preferencesSaved: "已保存日志与隐私偏好"
        case .settingsRestored: "已恢复设置"
        case .diagnosticsChecked: "已完成本地诊断"
        case .settingsReadFailed: "无法读取应用设置"
        case .settingsSaveFailed: "设置保存失败"
        case .settingsConflict: "设置文件发生外部变更，保存已中止"
        case .stateSaveFailed: "运行状态未能保存"
        case .startupInterrupted: "上次未正常退出，已暂停自动恢复"
        case .generalSaved: "已保存通用设置"
        case .appearanceSaved: "已保存外观设置"
        case .listenersSaved: "已保存本地代理设置"
        case .captureSaved: "已保存网络接管设置"
        case .kernelSettingsSaved: "已保存内核偏好"
        case .backupSaved: "已保存数据备份"
        case .backupFailed: "创建数据备份失败"
        case .restoreFailed: "读取或恢复设置失败"
        case .settingsExported: "已导出设置"
        case .exportFailed: "导出设置失败"
        case .portBlocked: "代理端口检测未通过"
        case .startupBlocked: "启动检查未通过"
        case .profileChanged: "当前配置已切换"
        case .modeChanged: "路由模式已切换"
        case .proxyChanged: "已更改代理选择"
        case .sourcesReadFailed: "配置来源读取失败，已暂停写入"
        case .sourceAdded: "已添加订阅"
        case .sourceAddFailed: "添加订阅失败"
        case .sourceRemoved: "已移除配置来源"
        case .sourceEdit: "已更新配置来源信息"
        case .sourceWriteFailed: "配置来源保存失败"
        case .sourceCleanupFailed: "配置来源已移除，凭据或缓存未完全清理"
        case .sourceBlocked: "配置仍被引用，已阻止删除"
        case .localCreated: "已新建本地配置"
        case .localCopied: "已复制本地配置"
        case .localImported: "已导入本地配置"
        case .localReplaced: "已替换本地配置"
        case .localImportFailed: "新建或导入本地配置失败"
        case .localSaved: "本地配置已保存"
        case .overridesSaved: "已保存订阅覆写"
        case .editFailed: "配置编辑保存失败"
        case .refreshStarted: "正在手动更新订阅"
        case .scheduledRefreshStarted: "正在自动更新订阅"
        case .updated: "订阅更新完成"
        case .unchanged: "订阅检查完成，内容未变"
        case .updateFailed: "手动更新订阅失败"
        case .scheduledUpdateFailed: "自动更新订阅失败"
        case .rulesSaved: "已保存分流规则"
        case .rulesFailed: "分流规则保存失败"
        case .rulesPaused: "已暂停分流规则"
        case .rulesResumed: "已恢复分流规则"
        case .libraryRecovered: "个人代理和规则已恢复可读"
        case .libraryReadFailed: "个人代理和规则读取失败"
        case .proxySaved: "已保存个人代理变更"
        case .proxyFailed: "个人代理保存失败"
        }
    }

    public var destination: LogLink? {
        switch self {
        case .credentialCleanupFailed, .credentialsRestored, .authEnabled, .authDisabled, .authUpdated: .setting(.auth)
        case .logReadFailed, .logWriteFailed, .logFull, .logClearFailed: .setting(.disk)
        case .rollbackIncomplete, .restoreRolledBack: .setting(.restore)
        case .startupNoListener: .setting(.ports)
        case .releaseFailed, .releaseAvailable: .setting(.update)
        case .preferencesSaved: .setting(.appLevel)
        case .credentialsFailed: .setting(.auth)
        case .loginFailed: .setting(.login)
        case .diagnosticsWarning, .diagnosticsFailed, .diagnosticsChecked, .startupBlocked: .setting(.diagnostics)
        case .portBlocked, .listenersSaved: .setting(.ports)
        case .captureSaved: .setting(.capture)
        case .appearanceSaved: .setting(.scheme)
        case .kernelSettingsSaved: .setting(.engine)
        case .backupSaved, .backupFailed: .setting(.backup)
        case .globalChanged, .invalidExit, .favoritesSaved, .favoritesFailed, .proxyChanged, .proxySaved, .proxyFailed: .proxies
        default: nil
        }
    }
}
