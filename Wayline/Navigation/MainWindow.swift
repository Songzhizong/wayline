import WaylineApplication
import SwiftUI
import WaylineDomain

struct ProxyRecoveryNotice: View {
    let message: String
    let action: String
    let enabled: Bool
    let confirm: () -> Void
    let dismiss: () -> Void

    var body: some View {
        WaylineNotice(message, kind: .warning) {
            HStack {
                Button(action, action: confirm).buttonStyle(.waylinePrimary)
                Button(String(localized: "保留现状", table: "Runtime"), action: dismiss).buttonStyle(.waylineGhost)
            }.controlSize(.small).disabled(!enabled)
        }
    }
}

struct ProxyWaitingNotice: View {
    let model: OverviewModel
    let capture: SystemCapture

    var body: some View {
        WaylineNotice(capture.waitingMessage,
                      title: String(localized: "等待恢复接管", table: "Runtime")) {
            HStack {
                Button(String(localized: "立即接管", table: "Runtime")) { Task { await capture.reclaim() } }
                    .buttonStyle(.waylinePrimary)
                Button(String(localized: "停止等待", table: "Runtime")) { model.systemProxyEnabled = false }
                    .buttonStyle(.waylineGhost)
            }.controlSize(.small).disabled(!model.canToggle(.system))
        }
    }
}

struct MainWindow: View {
    @Environment(\.wayline) private var theme
    private let subscriptions: SubscriptionStore
    private let session: AppSession
    private let model: OverviewModel
    @ViewState private var selection: Destination
    @ViewState private var detailSize = CGSize(width: 655, height: 720)
    private var detailWidth: CGFloat { detailSize.width }
    private var proxyLayout: ProxyLayout { ProxyLayout(width: detailWidth) }

    private var page: Destination {
        get { selection }
        nonmutating set {
            guard newValue != selection else { return }
            session.panel.activity.retainPrevious(selection, for: newValue)
            selection = newValue
        }
    }

    @ViewState private var blocked: SettingsStore.PortBlock?
    @ViewState private var failure: SettingsStore.StartBlock?

    init(session: AppSession, initialPage: Destination = .overview) {
        _selection = State(initialValue: initialPage)
        subscriptions = session.subscriptions
        model = session.overview
        self.session = session
    }

    init(environment: AppEnvironment, initialPage: Destination = .overview) {
        self.init(session: AppSession(environment: environment), initialPage: initialPage)
    }

    @ViewState private var search = GlobalSearch()
    @ViewState private var setupStart: CaptureMode?

    // Allow port and configuration prompts to present after the guide has closed.
    private func startFromGuide() {
        guard let mode = setupStart else { return }
        setupStart = nil
        guard model.canChooseSetupMode else { return }
        model.settings.startCapture(mode)
    }

    private func openResult(_ row: SearchResult) {
        search.query = ""
        NSApp.keyWindow?.makeFirstResponder(nil)
        switch row.id {
        case .page: break
        case .guide: session.navigation.showingGuide = true; return
        case .setting(let id): session.navigation.show(id)
        case .subscription(let id): model.subscriptionJump = .init(id: id, token: nil)
        case .resource(let id, let token): model.subscriptionJump = .init(id: id, token: token)
        case .group(let id): model.proxyJump = id
        case .node: model.nodeJump = row.node
        case .rule(let id): model.ruleJump = id
        case .service(let id): model.serviceJump = id
        }
        page = row.id.page
    }

    private var navigation: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            MainSidebar(session: session, search: search, selection: Binding(get: { page }, set: { page = $0 }),
                        open: openResult)
        } detail: {
            VStack(spacing: 0) {
                Divider()
                notices
                // Keep scrolled rows below the transparent window toolbar.
                content.clipped().environment(\.membershipViewport, detailSize)
                    .environment(\.openSelectionRules, { page = .rules })
                if model.local == nil {
                    Label(model.runtimeNotice, systemImage: "flask")
                        .font(theme.fonts.caption)
                        .foregroundStyle(theme.colors.muted)
                        .padding(.vertical, 4)
                }
            }
            // A zero-width sizing pass can wrap a notice one character per line.
            // Let the window set the minimum height for the entire detail column.
            .frame(minHeight: 0)
            .modifier(MainWindowFeedback(store: subscriptions, nodes: model.nodes))
            .waylineFeedbackLayer()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { detailSize = $0 }
            .scrollContentBackground(.hidden)
            .toolbarBackground(.hidden, for: .windowToolbar)
            .navigationTitle(page.localizedTitle)
            .toolbar {
                if page == .proxies || page == .overview {
                    WaylinePageHeader(page: page, compact: proxyLayout.compactToolbar) {
                        if page == .proxies {
                            activeConfiguration
                            ProxyToolbar(model: model, compact: proxyLayout.compactToolbar,
                                         showExit: proxyLayout.inlineExit && model.mode == .global)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if page == .proxies, !model.nodes.ready, model.nodes.errorMessage != nil {
            WaylineNotice(String(localized: "无法重新读取收藏。", table: "Nodes"), kind: .error) {
                Button("重新读取") { Task { await model.nodes.load() } }
                    .buttonStyle(.waylineGhost).controlSize(.small)
            }.padding(.horizontal, 20).padding(.top, 10)
        }
        if let capture = model.local?.capture, capture.waitingForProxy, !capture.uncertain {
            ProxyWaitingNotice(model: model, capture: capture).padding(.horizontal, 20).padding(.top, 10)
        }
        if let capture = model.local?.capture,
           let warning = capture.warning ?? (capture.recoveryNeedsAttention ? String(localized: "无法确认系统代理是否已恢复，请检查系统服务。", table: "Navigation") : nil) {
            if let item = capture.replacement, !capture.uncertain {
                ProxyRecoveryNotice(message: warning, action: item.action,
                                    enabled: model.canToggle(.system) && !capture.managing,
                                    confirm: { capture.confirm(item) }, dismiss: { capture.dismiss(item) })
                    .padding(.horizontal, 20).padding(.top, 10)
            } else {
                HStack {
                    WaylineNotice(warning, kind: .error)
                    Button("检查服务") { session.navigation.show(.service) }
                }.padding(.horizontal, 20).padding(.top, 10)
            }
        }
        if let warning = model.local?.message, page != .rules || warning != model.local?.configurationFailure {
            HStack {
                WaylineNotice(warning, kind: .error)
                if model.running { Button("重新应用") { model.local?.schedule() } }
            }.padding(.horizontal, 20).padding(.top, 10)
        }
        if page == .overview || page == .proxies {
            if let failure = model.choiceFailure {
                if failure != model.local?.message {
                    WaylineNotice(failure, kind: .error).padding(.horizontal, 20).padding(.top, 10)
                }
            } else if model.local?.configurationFailure == nil, let notice = model.selectionNotice {
                WaylineNotice(notice, kind: .info).padding(.horizontal, 20).padding(.top, 10)
            }
        }
        // The rules and proxy pages already show the library failure with a reload action.
        if let issue = model.compositionIssue, page != .rules || model.ruleFailure == nil,
           page == .overview || page == .proxies || page == .rules,
           page == .overview || issue != .library || model.personal.failure == nil {
            HStack {
                let onRules = page == .rules
                let title = onRules && model.personal.lastRuleSave?.revision == model.personal.value.ruleSet.revision
                    ? model.ruleApplyStatus.title : String(localized: "最新配置未应用", table: "Rules")
                WaylineNotice(onRules ? model.local?.configurationFailure ?? issue.message : issue.message,
                              kind: .error, title: onRules ? title : nil)
                Spacer()
                switch issue {
                case .personal(let failure):
                    Button("定位分流规则") { model.ruleJump = failure.id; page = .rules }
                case .library:
                    if page != .rules { Button("查看分流规则") { page = .rules } }
                case .global:
                    Button("选择出口") { model.requestExit(model.global) }
                case .group:
                    if page != .proxies { Button("查看代理") { page = .proxies } }
                default:
                    Button("查看订阅") {
                        if let id = model.current?.id { subscriptions.select(id) }
                        page = .subscriptions
                    }
                }
            }.buttonStyle(.waylineGhost).controlSize(.small).padding(.horizontal, 20).padding(.top, 10)
        }
        if page == .overview, let block = model.settings.startBlock {
            StartupBanner(store: model.settings, navigation: session.navigation, block: block)
        } else if page == .overview, let notice = model.settings.startupNotice {
            HStack {
                Label(notice.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(theme.colors.warning)
                Spacer()
                if notice == .missingListener {
                    Button("管理本地代理") {
                        session.navigation.show(.ports)
                        page = .settings
                    }.buttonStyle(.waylineGhost).controlSize(.small)
                }
                Button("关闭提示", systemImage: "xmark") { model.settings.dismissStartupNotice() }
                    .buttonStyle(.waylineIcon).controlSize(.small).help("关闭提示")
            }.font(theme.fonts.compactBody).padding(.horizontal, 20).padding(.top, 12)
        }
    }

    private var activeConfiguration: some View {
        @Bindable var model = model
        return ConfigurationMenu(purpose: .active, glyph: model.profileGlyph(model.profile), choices: model.choices, selection: $model.profile, reset: "", label: { model.label($0) })
            .frame(maxWidth: proxyLayout.compactToolbar ? 144 : 206)
    }

    private var windowContent: some View {
        navigation
        // Keep one backdrop behind both columns throughout navigation.
        .background { WaylineWindowBackground() }
        .background { PanelAnchor(panel: session.panel) }
        .tint(theme.colors.accent)
        .frame(minWidth: 900, minHeight: 560)
        .onChange(of: session.dock.mode) { _, _ in session.dock.refresh() }
        .onChange(of: model.settings.loadError) { _, _ in session.dock.refresh() }
        .onChange(of: session.navigation.destination, initial: true) { _, target in
            guard let target else { return }
            page = target
            session.navigation.destination = nil
        }
        .onChange(of: session.navigation.searchRequested, initial: true) { _, requested in
            guard requested else { return }
            session.navigation.searchRequested = false
            search.focus += 1
        }
        .onChange(of: session.navigation.settingsRequested, initial: true) { _, requested in
            guard requested else { return }
            page = .settings
            session.navigation.settingsRequested = false
        }
        .onChange(of: session.navigation.request, initial: true) { _, request in
            if request != nil { page = .settings }
        }
        .disabled(session.installation?.removed == true)
        .overlay {
            if session.installation?.removed == true {
                VStack(spacing: 12) {
                    WaylineLoadingState(String(localized: "已卸载，正在退出…", table: "Navigation"), style: .local)
                    if let message = session.installation?.message { Text(message) }
                }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .sheet(isPresented: Binding(get: { model.serviceAccess?.showing == true },
                                    set: { if !$0, model.serviceAccess?.showing == true { model.serviceAccess?.cancel() } }),
               onDismiss: { model.serviceAccess?.dismissed() }) {
            if let access = model.serviceAccess { ServiceAccessDialog(access: access) }
        }
        .sheet(isPresented: Bindable(session.navigation).showingGuide, onDismiss: startFromGuide) {
            FirstRunView(session: session, startAfterDismissal: $setupStart, manual: true)
        }
        .sheet(isPresented: Binding(get: { session.installation?.presenting == true },
                                    set: { session.installation?.presenting = $0 }), onDismiss: {
            page = subscriptions.items.isEmpty ? .subscriptions : .overview
            startFromGuide()
        }) {
            FirstRunView(session: session, startAfterDismissal: $setupStart)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Let AppKit finish its activation event before reconciling external state.
            Task {
                #if DEBUG
                if let capture = model.local?.capture, capture.needsApproval { await capture.refreshApproval() }
                #endif
                guard let installation = session.installation, installation.canRefreshService else { return }
                await session.startup.refreshInBackground()
                await installation.refreshOnActivation(session)
            }
        }
        .sheet(item: Binding(get: { model.exitRequest }, set: { model.exitRequest = $0 })) { request in
            GlobalExitDialog(model: model, request: request)
        }
        .task { await model.nodes.load() }
        // The real runtime publishes its own connections. Only simulated connections
        // need to rebuild their context when the power phase changes.
        .onChange(of: model.local == nil ? model.power.phase : nil, initial: true) { model.refreshConnections() }
        .onChange(of: model.capture) { model.refreshConnections() }
        .onChange(of: model.settings.startBlock?.id, initial: true) { _, _ in
            guard let block = model.settings.startBlock, !block.automatic else { return }
            failure = block
        }
    }

    private var startupAlerts: some View {
        windowContent
        .alert(failure?.title ?? String(localized: "启动受阻"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        ), presenting: failure) { block in
            Button("取消", role: .cancel) { model.settings.dismissStartBlock() }
            Button(block.issues.count == 1 ? String(localized: "前往设置") : String(localized: "查看并修复…")) {
                session.navigation.repair(block)
            }
        } message: { block in
            Text(block.detail + (model.running ? String(localized: "\n当前会话保持运行。", table: "Navigation") : ""))
        }
        .onChange(of: model.settings.portBlock?.id, initial: true) { _, _ in
            blocked = model.settings.portBlock
        }
        .alert(String(localized: "暂停分流规则？", table: "Navigation"), isPresented: Binding(
            get: { model.personal.confirmPause }, set: { model.personal.confirmPause = $0 }
        )) {
            Button("取消", role: .cancel) {}
            Button("暂停", role: .destructive) { model.personal.pauseRules() }.keyboardShortcut(nil)
        } message: {
            Text("本次运行将跳过所有分流规则，包括内网代理和拒绝规则。全部已接管流量将使用默认分流。重新启动 Wayline 后自动恢复。", tableName: "Navigation")
        }
    }

    var body: some View {
        startupAlerts
            .environment(\.dialogHeight, detailSize.height)
        .alert("代理端口检测未通过", isPresented: Binding(
            get: { blocked != nil },
            set: { if !$0 { blocked = nil } }
        ), presenting: blocked) { block in
            Button("取消", role: .cancel) { model.settings.cancelPortCheck() }
            Button(String(localized: "管理端口…", table: "Navigation")) {
                model.settings.cancelPortCheck()
                session.navigation.show(.ports)
                page = .settings
            }
            Button("重新检测") {
                if model.settings.portBlock?.id == block.id { model.settings.retryPortCheck() }
            }
        } message: { block in
            Text(block.report.issues.joined(separator: "\n") +
                 (model.running ? String(localized: "\n当前会话保持运行。", table: "Navigation") : "") +
                 String(localized: "\n请释放端口或修改本地代理设置。重新检测通过后会继续原操作。", table: "Navigation"))
        }
        .alert(String(localized: "系统代理需要本地端口", table: "Navigation"), isPresented: Binding(
            get: { model.settings.portRequest != nil },
            set: { if !$0 { model.settings.portRequest = nil } }
        ), presenting: model.settings.portRequest) { request in
            Button("取消", role: .cancel) {}
            if !session.proxyEditor.changed {
                Button(request != .selectSystem ? String(localized: "启用并启动", table: "Navigation") : String(localized: "启用混合端口", table: "Navigation")) {
                    let saved = model.settings.settings
                    var candidate = saved.proxy
                    candidate.mixedPort = ProxyPort(enabled: true, port: saved.suggestedMixedPort)
                    Task {
                        guard await PortSaveConfirmation.approve(ListenerPorts(candidate), editor: session.proxyEditor),
                              saved == model.settings.settings, !session.proxyEditor.changed else { return }
                        model.settings.enableMixedPort(for: request, editor: session.proxyEditor)
                    }
                }
            }
            Button("管理本地代理") {
                session.navigation.show(.ports)
                page = .settings
            }
        } message: { request in
            if session.proxyEditor.changed {
                Text("本地代理有未保存的更改，请先保存可用端口或放弃草稿。", tableName: "Navigation")
            } else {
                let port = String(model.settings.settings.suggestedMixedPort)
                Text(request != .selectSystem ? String(localized: "启用混合端口 \(port) 并启动系统代理？", table: "Navigation") : String(localized: "启用混合端口 \(port) 并切换到系统代理？", table: "Navigation"))
            }
        }
        .settingsStorageAlert(model.settings.storageFailure,
                              hasDrafts: model.settings.storageFailure != nil && !session.drafts.changed.isEmpty) {
            model.settings.errorMessage = nil
        }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .overview, .proxies:
            frequentPages
        case .subscriptions:
            SubscriptionsView(store: subscriptions).environment(model)
        case .analysis:
            if !session.panel.activity.closed {
                AnalysisPage(session: session, width: detailWidth) { page = $0 }
            }
        case .connections:
            ConnectionsView(session: session) { page = $0 }
        case .dns:
            DNSPage(model: session.dns, compact: detailWidth < 820)
        case .rules:
            RulesView(model: model, compactToolbar: detailWidth < 780, navigate: { page = $0 })
        case .settings:
            SettingsPage(session: session)
        case .logs:
            LogsView(session: session, compact: detailWidth < 840)
        }
    }

    private var frequentPages: some View {
        let activity = session.panel.activity
        return ZStack {
            if page == .overview || activity.retainedPage == .overview {
                OverviewView(model: model, activity: activity, openRules: { page = .rules },
                             openPorts: { session.navigation.show(.ports); page = .settings },
                             subscriptions: subscriptions, openGuide: { session.navigation.showingGuide = true }, openProfile: {
                                 page = .subscriptions
                             }, openConnections: { id in model.connectionJump = id; page = .connections })
                    .pageVisible(page == .overview)
            }
            if page == .proxies || activity.retainedPage == .proxies {
                // The split view owns this viewport. Measuring the window's ideal
                // size should not lay out an unconstrained grid of proxy members.
                GeometryReader { pane in
                    ProxiesView(model: model, layout: ProxyLayout(width: pane.size.width))
                        .frame(width: pane.size.width, height: pane.size.height)
                }
                .pageVisible(page == .proxies)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: activity.retainedPage) {
            guard activity.retainedPage != nil else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            activity.releasePage()
        }
    }

}

private extension View {
    func pageVisible(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .disabled(!visible)
    }
}

private struct MainWindowFeedback: ViewModifier {
    @Environment(\.waylineNotify) private var notify
    let store: SubscriptionStore
    let nodes: NodesViewModel
    @ViewState private var beforeRefresh: [UUID: UUID?]?

    func body(content: Content) -> some View {
        content
            .onChange(of: nodes.ready && nodes.errorMessage != nil, initial: true) { _, failed in
                guard failed else { return }
                nodes.errorMessage = nil
                notify(String(localized: "收藏操作失败", table: "Navigation"), .error)
            }
            .onChange(of: store.updateBatch?.succeeded, initial: true) {
                guard let batch = store.updateBatch, batch.succeeded else { return }
                notify(String(localized: "订阅更新完成 · 已更新 \(batch.updated) · 无变化 \(batch.unchanged)", table: "Subscriptions"))
                store.dismissUpdateBatch()
            }
            .onChange(of: store.busy) { _, busy in
                // Record existing histories once per batch. An import, a cancelled refresh or
                // a scheduled update should never announce a successful manual refresh.
                if !busy.isEmpty {
                    // Batch updates and retries report their own totals.
                    if store.updateBatch?.complete == false {
                        beforeRefresh = nil
                        return
                    }
                    if beforeRefresh == nil {
                        var snapshot: [UUID: UUID?] = [:]
                        for item in store.items where !item.isLocal {
                            snapshot.updateValue(item.history.first?.id, forKey: item.id)
                        }
                        beforeRefresh = snapshot
                    }
                    return
                }
                guard let previous = beforeRefresh else { return }
                beforeRefresh = nil
                let results = store.items.compactMap { item -> Subscription.Update.Result? in
                    guard let old = previous[item.id], let event = item.history.first,
                          event.id != old, !event.automatic, !item.isLocal else { return nil }
                    return event.result
                }
                guard !results.isEmpty, results.allSatisfy({ $0.problem == nil }) else { return }
                notify(results.allSatisfy { $0 == .unchanged }
                    ? String(localized: "订阅已是最新", table: "Subscriptions")
                    : String(localized: "订阅更新成功", table: "Subscriptions"))
            }
    }
}
