import Foundation
import WaylineApplication
import WaylineDomain

extension AppSession {
    private var preferences: AdvancedSettings { overview.settings.settings.advanced }

    func log(_ event: ApplicationEvent, link: LogLink? = nil, operation: UUID? = nil,
             reason: LogReason? = nil, resource: UUID? = nil) {
        logs.record(event, link: link, operation: operation, reason: reason, resource: resource, preferences: preferences)
    }

    func connectLogs() {
        let settings = overview.settings
        if settings.loadError != nil { log(.settingsReadFailed) }
        switch settings.startupNotice {
        case .interrupted: log(.startupInterrupted)
        case .missingListener: log(.startupNoListener)
        default: break
        }
        if subscriptions.loadFailed { log(.sourcesReadFailed) }
        overview.power.phaseChanged = { [weak self] phase in self?.record(phase) }
        settings.stateChanged = { [weak self] old, new in
            guard let self else { return }
            if old.mockProfile != new.mockProfile {
                log(.profileChanged, link: UUID(uuidString: new.mockProfile).map(LogLink.configuration))
            }
            if old.mockMode != new.mockMode { log(.modeChanged) }
            if old.mockSelections != new.mockSelections { log(.proxyChanged) }
            if old.globalExits != new.globalExits { log(.globalChanged, link: .proxies) }
        }
        overview.nodes.logEvent = { [weak self] event in self?.log(event) }
        var failures = [String: (ConfigurationComposer.Issue, LogLink?)]()
        overview.checkedConfiguration = { [weak self] issue in
            guard let self else { return }
            let event: ApplicationEvent?
            var link = overview.current.map { LogLink.configuration($0.id) }
            switch issue {
            case .fallback: event = .fallbackMissing
            case .cycle: event = .referenceCycle
            case .global, .group: event = .invalidExit; link = .proxies
            case .personal(let failure):
                event = .invalidRule
                link = .rule(failure.id)
            case .configuration, .missing, .library: event = .compositionFailed
            case nil: event = nil
            }
            let profile = overview.profile
            if let issue, let event {
                if let last = failures[profile], last.0 == issue, last.1 == link { return }
                failures[profile] = (issue, link)
                log(event, link: link, resource: overview.current?.id)
            } else if failures.removeValue(forKey: profile) != nil {
                log(.compositionRecovered, link: link)
            }
        }
        subscriptions.logEvent = { [weak self] event, id, operation, reason in
            if event == .sourceRemoved, let id { failures.removeValue(forKey: id.uuidString) }
            if event == .sourcesReloaded, let self {
                let ids = Set(subscriptions.items.map(\.id))
                failures = failures.filter { UUID(uuidString: $0.key).map(ids.contains) ?? true }
            }
            self?.log(event, link: id.map(LogLink.configuration), operation: operation, reason: reason)
        }
        overview.personal.logEvent = { [weak self] event, id, operation, reason in
            let link = event.category == .route ? id.map(LogLink.rule) : LogLink.proxies
            self?.log(event, link: link, operation: operation, reason: reason, resource: id)
        }
    }

    private func record(_ phase: PowerSession.Phase) {
        let p = preferences
        if overview.local != nil {
            switch phase {
            case .starting: logs.append("正在准备本地代理", .system, report: "proxyStarting", preferences: p)
            case .failed: logs.append("本地代理启动失败或异常退出", .system, source: .core, level: .error, report: "proxyFailed", preferences: p)
            case .stopped: logs.append("本地代理已停止", .system, source: .core, report: "proxyStopped", preferences: p)
            case .localOnly: logs.append("本地代理运行中", .system, source: .core, report: "proxyRunning", preferences: p)
            case .running: break
            }
            return
        }
        switch phase {
        case .starting(1):
            logOperation = UUID()
            logs.append("正在启动模拟引擎", .system, operation: logOperation, preferences: p)
        case .starting:
            logs.append("模拟引擎准备中", .system, source: .core, level: .debug, operation: logOperation, preferences: p)
        case .failed:
            logs.append("模拟引擎启动失败", .system, source: .core, level: .error,
                        operation: logOperation, link: .setting(.diagnostics), preferences: p)
        case .stopped:
            logs.append("模拟引擎已停止", .system, source: .core, operation: logOperation, preferences: p)
        case .localOnly:
            logs.append("模拟引擎仅运行本地代理", .capture, source: .core, operation: logOperation, preferences: p)
        case .running:
            logs.append("模拟引擎运行中", .system, source: .core, operation: logOperation, preferences: p)
            logs.append(overview.capture == .tun ? "模拟接管方式为 TUN" : "模拟接管方式为系统代理",
                        .capture, source: .helper, operation: logOperation, link: .setting(.capture), preferences: p)

        }
    }

    // Only the isolated -MockSubscriptionCount … -OpenLogs environment calls this.
    func previewLogs() {
        logs.clear()
        let p = preferences, op = UUID()
        let base = Date.now.addingTimeInterval(-9)
        var offset = 0.0
        func add(_ text: StaticString, _ category: LogCategory, _ source: LogSource,
                 _ level: LogLevel = .info, report: StaticString? = nil, detail: MockLogDetail? = nil) {
            offset += 0.46
            logs.append(text, category, source: source, level: level, operation: op, detail: detail,
                        date: base.addingTimeInterval(offset), report: report, preferences: p)
        }
        add("已切换至配置「日常使用」", .configuration, .app, report: "profileChanged")
        add("有效配置检查完成", .configuration, .app, report: "configurationVerified")
        add("已加载分流规则 12 条", .route, .core, report: "rulesLoaded")
        add("HTTP 代理监听已启动", .proxy, .core, report: "httpListenerReady")
        add("SOCKS5 代理监听已启动", .proxy, .core, report: "socksListenerReady")
        add("正在创建虚拟网络接口", .capture, .helper, report: "tunPreparing")
        add("TUN 接口已就绪", .capture, .helper, report: "tunReady")
        add("模拟引擎启动完成", .system, .app, report: "simulationStarted")
        add("[UDP] time.example.org:123 → DIRECT", .connection, .core)
        add("[TCP] example.org:443 → DIRECT", .connection, .core)
        add("[DNS] 上游解析超时，正在重试", .dns, .core, .warning, report: "dnsTimeoutRetrying")
        add("[DNS] 重试成功，耗时 86 ms", .dns, .core, report: "dnsRetrySucceeded")
        add("代理服务器连接超时", .proxy, .core, .error, report: "proxyConnectionTimeout", detail:
            .init(app: "Safari", target: "example.com:443", entry: "TUN", transport: "TCP",
                  rule: "分流规则 · 开发网站", exit: "香港 01", raw: "dial tcp 192.0.2.1:443: i/o timeout"))
        add("[TCP] example.net:443 → 东京 02", .connection, .core)
        add("[TCP] api.example.org:443 → DIRECT", .connection, .core)
        logs.recordMihomo("[TCP] dial example.org:443 via DIRECT: i/o timeout", level: .warning, preferences: p)
    }
}

extension LogJournal {
    func recordMockConnection(_ row: Connection, preferences: AdvancedSettings) {
        // Proxy and routing rule names may come from a real configuration, even for synthetic traffic.
        let detail = MockLogDetail(app: row.process.label, target: row.target, entry: row.inbound,
                                   transport: row.transport, rule: row.origin.localizedTitle, exit: row.exit.result.localizedTitle)
        let failed = row.failure != nil
        let rejected = row.exit.result == .reject
        let message: StaticString = rejected ? "模拟连接被拒绝" : failed ? "模拟连接失败" : "模拟连接已建立"
        append(message, .connection, source: .core, level: rejected ? .warning : failed ? .error : .info,
               operation: row.id, link: .connection(row.id), detail: detail, date: row.started, preferences: preferences)
        append("模拟分流匹配", .route, source: .core, level: .debug, operation: row.id,
               link: row.ruleID.map(LogLink.rule), detail: detail, date: row.started, preferences: preferences)
    }
}
