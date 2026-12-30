import AppKit
import Observation
import WaylineApplication
import WaylineDomain

extension PowerSession.Phase {
    var badgeStatus: WaylineStatus {
        switch self {
        case .running: .init(title, .success)
        case .localOnly: .init(String(localized: "本地代理运行中"), .success)
        case .stopped: .init(title, .neutral)
        case .starting: .init(title, .progress)
        case .failed: .init(title, .error)
        }
    }

    var title: String {
        switch self {
        case .running: String(localized: "运行中")
        case .localOnly: String(localized: "仅本地代理")
        case .stopped: String(localized: "已停止")
        case .starting: String(localized: "启动中")
        case .failed: String(localized: "启动失败")
        }
    }

    var action: String {
        switch self {
        case .running: String(localized: "停止")
        case .localOnly: String(localized: "开启接管", table: "MenuBar")
        case .stopped: String(localized: "启动")
        case .starting: String(localized: "取消启动")
        case .failed: String(localized: "重试")
        }
    }
}

/// The icon is live. Build one stable, native command tree per opening.
@MainActor
final class WaylineMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let session: AppSession
    private var model: OverviewModel { session.overview }
    private var store: SettingsStore { model.settings }
    private var status: MenuBarStatus { session.menuStatus }
    private let menu = NSMenu()
    private var displayedIcon: RouteIcon?
    private var tracking = false
    private var pendingGroups: [ObjectIdentifier: (ProxyGroup, ProxySelection)] = [:]
    private var generation = 0
    private var ruleMenu: RuleMenu?
    private var measurements: [MeasurementMenu] = []
    private weak var updateRow: NSMenuItem?
    private var refreshCapture: (() -> Void)?
    private var refreshSubscription: (() -> Void)?

    init(session: AppSession) {
        self.session = session
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            // Opening the menu on mouse-down can consume the matching mouse-up
            // and leave the button tracking instead of dispatching Dock events.
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateIcon()
        observeMeasurements()
        observeUpdate()
    }

    @objc private func statusItemClicked(_ button: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp ||
            (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true) {
            session.panel.presentFromMenu()
            return
        }
        // Temporarily attach the native menu so AppKit handles anchoring and keyboard navigation.
        item.menu = menu
        button.performClick(nil)
    }

    // Update only the affected native rows. Rebuilding an open menu drops its submenu.
    private func observeMeasurements() {
        let nodes = model.nodes
        withObservationTracking {
            _ = nodes.measuring
            _ = nodes.pending
            _ = nodes.active
            _ = nodes.delays
            _ = nodes.failed
            _ = nodes.tested
            _ = store.settings.kernel.speedTest
            if tracking { measurements.forEach { $0.refresh() } }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeMeasurements() }
        }
    }

    private func observeUpdate() {
        withObservationTracking {
            let update = session.softwareUpdate
            let title = update.status
            updateRow?.title = title ?? ""
            updateRow?.isHidden = title == nil
            updateRow?.isEnabled = update.canCheck && session.panel.canNavigateFromMenu
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeUpdate() }
        }
    }

    private func updateIcon() {
        let icon = withObservationTracking {
            RouteIcon(model: model, sample: status.sample,
                      reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.updateIcon() }
        }
        guard icon != displayedIcon else { return }
        displayedIcon = icon
        let image = icon.image()
        image.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = icon.label
        item.button?.setAccessibilityLabel(icon.label)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu {
            tracking = true
            observeCapture(generation)
        }
    }

    private func observeCapture(_ token: Int) {
        guard tracking, token == generation else { return }
        withObservationTracking {
            refreshCapture?()
            refreshSubscription?()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeCapture(token) }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        item.menu = nil
        tracking = false
        // AppKit can dispatch the selected command after this delegate callback.
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.tracking, self.generation == token else { return }
            self.clearRows()
        }
    }

    private func clearRows() {
        refreshCapture = nil
        refreshSubscription = nil
        ruleMenu = nil
        measurements = []
        pendingGroups = [:]
        menu.removeAllItems()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu !== self.menu {
            guard let (group, snapshot) = pendingGroups.removeValue(forKey: ObjectIdentifier(menu)) else { return }
            menu.removeAllItems()
            populate(menu, group: group, snapshot: snapshot)
            return
        }
        guard !tracking else { return }
        generation &+= 1
        clearRows()
        let model = model, status = status, panel = session.panel
        let source = model.current.flatMap { current in session.subscriptions.items.first { $0.id == current.id } }
        let summary = source.flatMap { Self.subscriptionSummary($0) }
        let profiles = menu.branch(model.label(model.profile), value: summary, style: .summary)
        for name in model.choices {
            profiles.command(name.isEmpty ? String(localized: "取消使用并直连") : model.label(name), checked: name == model.profile,
                             enabled: panel.canNavigateFromMenu) {
                model.profile = name
                if model.exitRequest != nil { panel.presentFromMenu(.proxies) }
            }
        }
        profiles.divide()
        let sourceID = source?.id
        let updateSource = profiles.command(String(localized: "更新当前订阅", table: "MenuBar")) { [weak self] in
            guard let self, let sourceID, model.current?.id == sourceID else { return }
            session.subscriptions.refresh(sourceID)
        }
        let manage = profiles.command(String(localized: "管理订阅…", table: "MenuBar")) {
            panel.presentFromMenu(.subscriptions)
        }
        // Preserve the open submenu and its dimensions throughout background updates.
        refreshSubscription = { [weak self] in
            guard let self else { return }
            let subscriptions = session.subscriptions
            manage.isEnabled = panel.canNavigateFromMenu
            guard let sourceID, model.current?.id == sourceID else {
                updateSource.isEnabled = false
                return
            }
            updateSource.isEnabled = !subscriptions.loadFailed && subscriptions.editing != sourceID &&
                !subscriptions.busy.contains(sourceID) && subscriptions.items.contains { $0.id == sourceID && !$0.isLocal }
        }
        refreshSubscription?()
        let state = menu.note("")
        state.isHidden = model.local != nil && model.power.phase != .failed && !model.tunEnabled && !model.waitingForNetwork
        if let capture = model.local?.capture, let warning = capture.warning {
            menu.note(warning)
            if let item = capture.replacement, !capture.uncertain {
                menu.command(item.action, enabled: model.canToggle(.system) && !capture.managing) {
                    capture.confirm(item)
                }
            }
        }
        if let message = model.local?.message { menu.note(message) }
        if let notice = model.choiceFailure ?? model.selectionNotice { menu.note(notice) }
        notices()
        if let issue = model.compositionIssue {
            menu.note(String(localized: "配置需要修复 · ", table: "MenuBar") + issue.message)
            menu.command(String(localized: "查看问题…", table: "MenuBar"), enabled: panel.canNavigateFromMenu) { panel.presentFromMenu(.overview) }
        }
        menu.divide()
        let personal = model.personal
        if !personal.configuredRules.isEmpty || personal.failure != nil {
            ruleMenu = RuleMenu(parent: menu, model: model, panel: panel)
        }
        let modes = menu.branch(String(localized: "默认代理模式"), value: model.mode.localizedTitle)
        for mode in RoutingMode.allCases {
            modes.command(mode.localizedTitle, checked: mode == model.mode,
                          enabled: panel.canNavigateFromMenu && (mode != .rule || !model.profile.isEmpty)) {
                model.mode = mode
                if model.exitRequest != nil { panel.presentFromMenu(.proxies) }
            }
        }
        if model.mode == .global { globalMenu(model.global) }
        groupMenus()
        menu.divide()
        captureCommands(state: state)
        menu.divide()
        let command = store.settings.proxy.terminalCommand
        menu.command(String(localized: "复制终端代理命令"), enabled: command != nil && store.loadError == nil) {
            guard let command else { return }
            WaylineClipboard.write(command)
        }.toolTip = String(localized: "复制已保存的本机端口设置。请核对当前生效端口。", table: "MenuBar")
        menu.command(String(localized: "复制取消终端代理命令")) {
            WaylineClipboard.write(ProxySettings.unsetTerminalCommand)
        }.toolTip = String(localized: "在当前终端清除小写代理变量，不会恢复之前的值。")
        menu.divide()
        menu.command(String(localized: "打开管理面板", table: "MenuBar")) { panel.presentFromMenu() }
        menu.command(String(localized: "查看连接"), enabled: panel.canNavigateFromMenu) { panel.presentFromMenu(.connections) }
        menu.command(String(localized: "设置…"), key: ",", enabled: panel.canNavigateFromMenu) { panel.presentFromMenu(.settings) }
        let update = session.softwareUpdate
        updateRow = menu.command(update.status ?? "", enabled: update.canCheck && panel.canNavigateFromMenu) {
            update.activate()
        }
        updateRow?.isHidden = update.status == nil
        menu.divide()
        menu.command(String(localized: "显示实时网速"), checked: status.showsRates, enabled: store.loadError == nil) {
            status.showsRates.toggle()
        }
        menu.command(String(localized: "退出 Wayline", table: "MenuBar"), key: "q") { NSApp.terminate(nil) }
    }

    private func captureCommands(state: NSMenuItem) {
        let store = store, power = model.power
        // Keep row identities stable if an asynchronous start finishes during tracking.
        let cancel = menu.command(String(localized: "取消启动")) {
            if store.checkingPorts { store.cancelPortCheck() }
            else if case .starting = power.phase { store.stopPower() }
        }
        let proxy = menu.captureCommand(String(localized: "系统代理")) { [weak self] in
            guard let self else { return }
            model.systemProxyEnabled.toggle()
            presentIfNeeded()
        }
        let tun = menu.captureCommand(String(localized: "TUN 模式")) { [weak self] in
            guard let self else { return }
            model.tunEnabled.toggle()
            presentIfNeeded()
        }
        let dns = session.dns
        let protection = menu.captureCommand(String(localized: "DNS 保护", table: "DNS"), style: .dns) {
            dns.toggle()
        }
        let line = NSMenuItem.separator()
        menu.addItem(line)
        let start = menu.command(String(localized: "启动本地代理")) { [weak self] in
            store.startLocal()
            self?.presentIfNeeded()
        }
        let stop = menu.command(String(localized: "停止本地代理")) {
            if power.phase == .localOnly { store.stopPower() }
        }
        refreshCapture = { [weak self] in
            guard let self else { return }
            let starting: Bool
            if case .starting = power.phase { starting = true } else { starting = false }
            let busy = starting || store.checkingPorts
            state.isHidden = model.local != nil && power.phase != .failed && !model.tunEnabled && !model.waitingForNetwork
            if !state.isHidden { state.title = model.statusTitle + " · " + model.runtimeNotice }
            cancel.isHidden = !busy
            cancel.title = store.checkingPorts ? String(localized: "取消检测") : String(localized: "取消启动")
            proxy.state = model.systemProxyEnabled ? .on : .off
            proxy.isEnabled = model.canToggle(.system)
            proxy.toolTip = model.tunEnabled ? model.captureHelp : nil
            (proxy.view as? MenuCommandView)?.syncState()
            tun.state = model.tunEnabled ? .on : .off
            tun.isEnabled = model.canToggle(.tun)
            let current = dns.protection
            let managed = current == .managedByTUN
            let afterTUN = dns.resumeHint ?? String(localized: "关闭 TUN 后，独立 DNS 保护将保持关闭。", table: "MenuBar")
            tun.toolTip = managed ? afterTUN : model.captureHelp
            (tun.view as? MenuCommandView)?.syncState()
            protection.state = current == .waiting || current == .waitingForNetwork ? .mixed : current == .enabled || managed ? .on : .off
            protection.isEnabled = dns.canToggle
            let scope = dnsScopes[dns.settings.scope] ?? ""
            let failed = current == .off && dns.protectionError != nil
            let detail: String
            if dns.unreadable { detail = String(localized: "无法读取 DNS 配置", table: "DNS") }
            else if failed {
                detail = dns.restoreFailed ? String(localized: "恢复失败 · 重试", table: "MenuBar")
                    : String(localized: "未开启 · 重试", table: "MenuBar")
            } else if current == .enabled { detail = scope }
            else if current == .startingTUN { detail = String(localized: "切换中…", table: "MenuBar") }
            else { detail = DNSPage.protectionStatus(current).title }
            let help: String? = switch current {
            case .managedByTUN: afterTUN
            case .uncertain: dns.restriction
            case .off: dns.protectionError ?? String(localized: "开启 DNS 保护（\(scope)）", table: "MenuBar")
            case .enabled, .waiting, .waitingForNetwork: String(localized: "关闭 DNS 保护", table: "DNS")
            default: nil
            }
            protection.toolTip = dns.unreadable ? detail : help
            protection.view?.toolTip = protection.toolTip
            protection.view?.setAccessibilityHelp(protection.toolTip)
            (protection.view as? MenuCommandView)?.syncState(detail, warning: failed || current == .uncertain || dns.unreadable)
            start.isHidden = power.phase != .stopped && power.phase != .failed
            start.isEnabled = model.canChangeCapture
            stop.isHidden = power.phase != .localOnly
            stop.isEnabled = !busy
            line.isHidden = start.isHidden && stop.isHidden
        }
        refreshCapture?()
    }

    private func presentIfNeeded() {
        if store.portRequest != nil || store.startBlock?.automatic == false || store.errorMessage != nil {
            session.panel.presentFromMenu()
        }
    }

    private func notices() {
        let store = store, panel = session.panel, navigation = session.navigation
        if let failure = store.startBlock {
            if failure.issues.isEmpty { menu.note(String(localized: "参数已修复，可重新检查。")) }
            else {
                menu.note(failure.title + " · " + failure.detail)
                menu.command(String(localized: "查看并修复…")) {
                    navigation.repair(failure)
                    panel.presentFromMenu()
                }
            }
            menu.command(failure.retryTitle) { [weak self] in
                store.retryStart()
                self?.presentIfNeeded()
            }
            menu.command(String(localized: "取消本次操作", table: "MenuBar")) { store.dismissStartBlock() }
        } else if let block = store.portBlock {
            for issue in block.report.issues { menu.note(issue) }
            menu.command(String(localized: "重新检测并继续", table: "MenuBar")) { store.retryPortCheck() }
            menu.command(String(localized: "管理本地代理…", table: "MenuBar")) {
                store.cancelPortCheck()
                navigation.show(.ports)
                panel.presentFromMenu()
            }
            menu.command(String(localized: "取消本次操作", table: "MenuBar")) { store.cancelPortCheck() }
        } else if store.portRequest != nil {
            menu.note(String(localized: "系统代理缺少可用的本地端口", table: "MenuBar"))
            menu.command(String(localized: "处理启动问题…", table: "MenuBar")) { panel.presentFromMenu() }
            menu.command(String(localized: "取消本次操作", table: "MenuBar")) { store.portRequest = nil }
        } else if store.loadError != nil {
            menu.note(String(localized: "设置读取失败，请打开管理面板恢复设置", table: "MenuBar"))
        } else if let notice = store.startupNotice {
            menu.note(notice.message)
        } else if model.power.phase == .failed && model.local?.message == nil && model.local?.capture?.warning == nil {
            menu.note(model.power.failedLocalStart ? String(localized: "本地代理启动失败，请重试", table: "MenuBar") : String(localized: "模拟引擎启动失败，请重试", table: "MenuBar"))
        }
    }

    private func globalMenu(_ route: GlobalRoute) {
        let model = model, panel = session.panel
        let current = route.result.memberLabel(personal: model.personal, title: route.label)
        let exits = menu.branch(String(localized: "全局出口"), value: current.title, valueIcon: current.region?.menuImage)
        func add(_ title: String, _ id: String?, to parent: NSMenu, icon: NSImage? = nil) {
            let key = route.profile
            parent.command(title, icon: icon, checked: route.pin == id,
                           enabled: panel.canNavigateFromMenu && route.resolve(id ?? route.automatic).usable) {
                guard model.mode == .global else { return }
                model.chooseExit(id, for: key, from: key)
            }
        }
        func addNode(_ node: ProxyNode, to parent: NSMenu) {
            let label = MemberIdentity(.node(node), personal: model.personal)
            add(label.title, node.id, to: parent, icon: label.region?.menuImage)
        }
        if let automatic = route.automatic {
            let label = route.resolve(automatic).memberLabel(personal: model.personal)
            add(String(localized: "跟随主要出口 · ") + label.title, nil, to: exits, icon: label.region?.menuImage)
            exits.divide()
        }
        for group in route.groups { add(group.name, group.id, to: exits) }
        if !route.personal.isEmpty {
            let mine = exits.branch(String(localized: "我的代理"))
            for member in route.personal {
                if let node = member.node { addNode(node, to: mine) }
                else { add(member.name, member.id, to: mine) }
            }
        }
        if let nodes = model.current?.nodes, !nodes.isEmpty {
            let list = exits.branch(String(localized: "当前配置节点", table: "MenuBar"))
            for node in nodes.prefix(30) { addNode(node, to: list) }
            if nodes.count > 30 { list.note(String(localized: "更多节点请用「选择节点…」搜索", table: "MenuBar")) }
        }
        exits.command(String(localized: "选择节点…"), enabled: panel.canNavigateFromMenu) {
            model.requestExit(model.global)
            panel.presentFromMenu(.proxies)
        }
    }

    private func groupMenus() {
        let snapshot = model.proxies
        let groups = snapshot.groups
        guard !groups.isEmpty else { return }
        menu.divide()
        let height = item.button?.window?.screen?.visibleFrame.height ?? 800
        let capacity = max(3, min(12, Int(height / 25) - menu.items.count { !$0.isHidden } - 14))
        let count = groups.count <= capacity + 1 ? groups.count : capacity
        for group in groups.prefix(count) { add(group, to: menu, snapshot: snapshot) }
        if count < groups.count {
            let more = menu.branch(String(localized: "其他策略组（\(groups.count - count)）", table: "MenuBar"))
            for group in groups.dropFirst(count) { add(group, to: more, snapshot: snapshot) }
        }
    }

    private func add(_ group: ProxyGroup, to parent: NSMenu, snapshot: ProxySelection) {
        let label = snapshot.memberLabel(group, personal: model.personal)
        let submenu = parent.branch(group.name, value: label.title, valueIcon: label.region?.menuImage)
        submenu.delegate = self
        submenu.note(String(localized: "载入中…", table: "MenuBar"))
        pendingGroups[ObjectIdentifier(submenu)] = (group, snapshot)
    }

    private func populate(_ submenu: NSMenu, group: ProxyGroup, snapshot: ProxySelection) {
        let model = model, panel = session.panel
        let current = snapshot.selected(group)
        if group.mode != .select { submenu.note(group.mode.localizedTitle + String(localized: " · 由策略决定", table: "MenuBar")) }
        let targets = group.members.compactMap(\.node)
        let measurement = targets.isEmpty ? nil : MeasurementMenu(submenu, model: model, targets: targets)
        if let measurement { measurements.append(measurement) }
        if !submenu.items.isEmpty { submenu.divide() }
        if group.members.isEmpty { submenu.note(String(localized: "暂无成员")) }
        for member in group.displayMembers {
            let label = MemberIdentity(member, personal: model.personal).label(in: group)
            let name = label.title
            let row = submenu.command(name, icon: label.region?.menuImage, checked: current?.id == member.id,
                                      enabled: group.mode == .select && !group.shadowedIDs.contains(member.id)) {
                model.select(member, in: group, using: snapshot)
            }
            if let node = member.node {
                measurement?.append(row, name: name, id: node.id)
            }
        }
        submenu.divide()
        submenu.command(String(localized: "在代理页面中查看…", table: "MenuBar"), enabled: panel.canNavigateFromMenu) {
            guard model.profile == snapshot.profile, panel.canNavigateFromMenu else { return }
            model.proxyJump = group.id
            panel.presentFromMenu(.proxies)
        }
        measurement?.refresh()
    }

    static func subscriptionSummary(_ source: Subscription, now: Date = .now) -> String? {
        guard !source.isLocal else { return nil }
        var parts = [String]()
        if let usage = source.usage, usage.total > 0 {
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
            parts.append("\(usage.used.formatted(format))/\(usage.total.formatted(format)) GiB")
        }
        if let end = source.expiresAt {
            let calendar = Calendar.current
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                               to: calendar.startOfDay(for: end)).day ?? 0
            parts.append(end <= now ? String(localized: "已到期") : days == 0 ? String(localized: "今日到期", table: "MenuBar") : String(localized: "剩余\(days)天", table: "MenuBar"))
        } else if let text = source.expiry, !text.isEmpty {
            parts.append(text)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
