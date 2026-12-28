import SwiftUI
import WaylineApplication
import WaylineDomain

struct VerificationButton: View {
    static let title = String(localized: "验证分流", table: "Rules")
    static let symbol = "point.topleft.down.to.point.bottomright.curvepath"
    let perform: () -> Void
    var body: some View {
        Button(action: perform) {
            ViewThatFits(in: .horizontal) {
                Label(Self.title, systemImage: Self.symbol).fixedSize()
                Image(systemName: Self.symbol)
            }
        }.buttonStyle(.waylineSecondary).controlSize(.regular).layoutPriority(-1)
            .accessibilityLabel(Self.title).help(Self.title)
    }
}

struct VerificationDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let request: VerificationRequest
    let missing: Set<UUID>
    let open: (VerificationCheck.Action) -> Void
    @ViewState private var run: VerificationRun?
    @ViewState private var earlier: PersonalRule?
    @ViewState private var narrowing = false
    @ViewState private var scope = VerificationScope()
    @ViewState private var suggestions = [Connection]()
    @ViewState private var port = ""
    @ViewState private var details = false
    @ViewState private var member: UUID?

    private var check: VerificationCheck { run?.check ?? VerificationCheck(model, request: request, missing: missing) }
    private var observing: Bool { run?.evidence.result == .observing }
    private var preview: Bool { model.local == nil }
    private func canStart(_ check: VerificationCheck) -> Bool {
        if run != nil || earlier != nil { return true }
        if case .wait = check.action { return false }
        if check.action != nil { return true }
        guard port.isEmpty || (1...65535).contains(Int(port) ?? 0) else { return false }
        var selected = scope
        selected.port = Int(port)
        return selected == .init() || selected.fits(check.rule, processes: suggestions.map(\.process))
    }

    private var success: Bool { run?.evidence.result == .confirmed && run?.check.rule.isGroup == false }
    private var preceding: PersonalRule? {
        guard let run, run.evidence.result == .mismatch, let example = run.evidence.example, run.current(model) else { return nil }
        return run.earlierRule(for: example)
    }

    var body: some View {
        let current = check
        let enabled = canStart(current)
        FrostDialog(size: .large, title: String(localized: "分流验证", table: "Rules"), subtitle: current.rule.name,
                    symbol: VerificationButton.symbol, tint: theme.colors.mint, helpContent: AnyView(help),
                    leadingAction: AnyView(leading), enabled: enabled,
                    cancelTitle: cancelTitle,
                    cancel: cancel, primary: primary(current), submit: submit) {
            if preview { Text(String(localized: "模拟预览 · 未接管网络", table: "Rules")).foregroundStyle(theme.colors.muted) }
            if let earlier {
                WaylineNotice(String(localized: "此规则排在验证对象之前。调整顺序或匹配条件后，可重新验证。", table: "Rules"), kind: .info, title: earlier.name)
                conditions(earlier, outlet: model.outlet(earlier.exit), editable: false)
            } else if let run {
                VerificationResults(model: model, run: run, details: $details, member: $member, earlier: $earlier,
                                    adjustScope: { prepare(narrow: true) }, open: open)
            } else {
                preparation(current, validScope: enabled)
            }
        }
        .interactiveDismissDisabled(observing)
        .background {
            // With no secondary button the sheet has no Escape shortcut.
            if cancelTitle == nil {
                Button(primary(current), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .hidden().allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onChange(of: success) { _, confirmed in
            if confirmed, let run, run.evidence.counts.total <= 3 { details = true }
        }
        .onAppear {
            model.refreshConnections()
            if let seed = request.seed, let selected = VerificationScope(seed, for: current.rule) {
                suggestions = [seed]
                scope = selected
                port = selected.port.map(String.init) ?? ""
            }
        }
        .task(id: run.map(ObjectIdentifier.init)) { if let run { await run.monitor(model) } }
        .onDisappear { if let run, model.local?.verification === run { model.local?.verification = nil } }
    }

    private var help: some View {
        Text(String(localized: "只观察开始后由内核记录的新连接。短连接、被拒绝的请求或未进入代理的流量可能不会出现在快照中。策略组按经过的组判断，代理链按链身份判断，不能证明每一跳或网站可用。", table: "Rules"))
            .frame(width: 300).fixedSize(horizontal: false, vertical: true).padding()
    }

    @ViewBuilder private var leading: some View {
        if earlier == nil, let run {
            if observing {
                Button(String(localized: "延长 60 秒", table: "Rules")) { run.deadline = run.deadline.advanced(by: .seconds(60)) }.buttonStyle(.link)
            } else if preceding != nil || (run.evidence.result == .unknown && !details && run.evidence.counts.total > 0) {
                Button(String(localized: "重新验证", table: "Rules")) { prepare() }.buttonStyle(.link)
            } else if success {
                HStack {
                    Button(String(localized: "查看连接页", table: "Rules")) { open(.connection(nil)) }.buttonStyle(.link)
                    Spacer(minLength: 0)
                    Button(String(localized: "重新验证", table: "Rules")) { prepare() }.buttonStyle(.waylineSecondary).controlSize(.large)
                }.frame(maxWidth: .infinity).padding(.trailing, theme.metrics.medium)
            } else if run.evidence.counts.total > 0 {
                Button(details ? String(localized: "收起连接明细", table: "Rules") : String(localized: "查看全部连接", table: "Rules")) {
                    member = nil
                    details.toggle()
                }.buttonStyle(.link)
            } else {
                Button(String(localized: "查看连接页", table: "Rules")) { open(.connection(nil)) }.buttonStyle(.link)
            }
        }
    }

    private func primary(_ check: VerificationCheck) -> String {
        if earlier != nil { return String(localized: "在规则页查看", table: "Rules") }
        if observing { return String(localized: "结束并查看结果", table: "Rules") }
        if success { return String(localized: "完成") }
        if preceding != nil { return String(localized: "查看前序规则", table: "Rules") }
        if run?.evidence.result == .empty { return String(localized: "继续观察", table: "Rules") }
        if let run, run.evidence.result == .unknown, !details, run.evidence.counts.total > 0 {
            return String(localized: "查看连接明细", table: "Rules")
        }
        if let run { return run.evidence.result == .interrupted ? String(localized: "用当前配置重新验证", table: "Rules") : String(localized: "重新验证", table: "Rules") }
        switch check.action {
        case .locate: return String(localized: "定位问题规则", table: "Rules")
        case .edit: return check.invalidOutlet ? String(localized: "重新选择出口", table: "Rules") : String(localized: "编辑规则", table: "Rules")
        case .overview: return String(localized: "前往概览", table: "Rules")
        case .settings: return String(localized: "前往设置", table: "Rules")
        default: return String(localized: "开始验证", table: "Rules")
        }
    }

    private var cancelTitle: String? {
        if earlier != nil {
            return run == nil ? String(localized: "返回准备验证", table: "Rules") : String(localized: "返回验证结果", table: "Rules")
        }
        if observing { return nil }
        if success { return nil }
        if narrowing { return String(localized: "收起", table: "Rules") }
        return String(localized: "关闭")
    }

    private func cancel() {
        if earlier != nil { earlier = nil }
        else if observing { run?.finish(model) }
        else if narrowing { narrowing = false }
        else { dismiss() }
    }

    private func submit() {
        if let earlier { open(.locate(earlier.id)); return }
        if let run {
            if observing { run.finish(model); return }
            if success { dismiss(); return }
            if let preceding { earlier = preceding; return }
            if run.evidence.result == .unknown && !details && run.evidence.counts.total > 0 { details = true; return }
            let again = run.evidence.result == .empty && run.current(model)
            prepare()
            if !again { return }
        }
        let current = VerificationCheck(model, request: request, missing: missing)
        if let action = current.action { open(action); return }
        guard canStart(current) else { return }
        narrowing = false
        scope.port = Int(port)
        run = VerificationRun(current, model: model, scope: scope)
    }

    private func prepare(narrow: Bool = false) {
        if run?.current(model) != true { resetScope() }
        run = nil
        details = false
        member = nil
        narrowing = narrow
        if narrow { refreshSuggestions(for: check.rule) }
    }

    private func refreshSuggestions(for rule: PersonalRule) {
        let selected = suggestions.first { scope.application != nil && $0.process.key == scope.application }
        suggestions = VerificationScope.suggestions(for: rule, from: model.connections.overviewConnections)
        if let selected, !suggestions.contains(where: { $0.id == selected.id }) { suggestions.insert(selected, at: 0) }
    }

    private func resetScope() { scope = .init(); port = ""; narrowing = false }

    @ViewBuilder private func preparation(_ check: VerificationCheck, validScope: Bool) -> some View {
        if let issue = check.issue {
            WaylineNotice(issue, kind: check.invalidOutlet ? .error : .warning,
                          title: check.invalidOutlet ? String(localized: "出口失效", table: "Rules") : String(localized: "规则尚未应用", table: "Rules"))
            DialogSection {
                if let failure = model.ruleFailure, let row = model.personal.value.rules.rule(id: failure.id) {
                    VerificationField(String(localized: "受影响规则", table: "Rules"), "slider.horizontal.3", row.name)
                    DialogDivider()
                }
                VerificationField(String(localized: "预期出口", table: "Rules"), check.outlet.symbol, check.outlet.displayTitle, check.outlet.detail)
                if let status = model.local?.status {
                    DialogDivider()
                    VerificationField(String(localized: "正在运行", table: "Rules"), "clock", model.label(status.profile), status.since.formatted())
                }
            }
        } else {
            if let affected = check.unavailable {
                WaylineNotice(String(localized: "应用已移动或不可用，请重新绑定。", table: "Rules"), title: affected.name) {
                    Button(String(localized: "编辑规则", table: "Rules")) { open(.edit(affected.id)) }.buttonStyle(.link)
                }
            }
            if let overlap = check.overlap, let previous = check.earlier {
                WaylineNotice(overlap, title: previous.name) {
                    Button(String(localized: "查看前序规则", table: "Rules")) { earlier = previous }.buttonStyle(.link)
                }
            } else if check.unavailable == nil {
                WaylineNotice(String(localized: "仅观察新连接，不会修改规则、切换出口或断开已有连接。", table: "Rules"), kind: .info,
                              title: preview ? String(localized: "模拟规则已就绪", table: "Rules") : String(localized: "规则已应用", table: "Rules"))
            }
            VStack(spacing: theme.metrics.small) {
                HStack {
                    Text(String(localized: "验证范围", table: "Rules")).font(theme.fonts.section)
                    Spacer()
                    if scope != .init() || !port.isEmpty { Button(String(localized: "恢复全部", table: "Rules")) { resetScope() } }
                    Button(narrowing ? String(localized: "收起", table: "Rules") : String(localized: "缩小范围", table: "Rules"), systemImage: narrowing ? "chevron.up" : "chevron.down") {
                        if !narrowing { refreshSuggestions(for: check.rule) }
                        narrowing.toggle()
                    }
                }.buttonStyle(.link)
                conditions(check.rule, outlet: check.outlet, editable: true)
            }
            if !validScope {
                WaylineNotice(String(localized: "请填写规则范围内的单个域名或 IP、端口与协议。", table: "Rules"))
            } else {
                Label(String(localized: "开始后，请回到原应用重试操作。只观察接下来 60 秒内的新连接。", table: "Rules"), systemImage: "info.circle")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }

    private func conditions(_ row: PersonalRule, outlet: RuleOutlet, editable: Bool) -> some View {
        let apps = row.applications.map { app in
            if case .bundle(let path) = app { return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
            return app.value
        }
        let hosts = row.hasServices ? row.serviceSummary(model.personal.value.services) : row.addresses.joined(separator: ", ")
        let process = editable ? scope.application.flatMap { key in suggestions.first { $0.process.key == key }?.process.label } : nil
        let transport = editable && scope.transport != .any ? scope.transport : row.transport
        let ports = editable && !port.isEmpty ? port : row.ports
        let fixedApp = apps.count == 1 && scope.application == nil && (row.processPatterns ?? []).isEmpty
            && Set(suggestions.map(\.process.key)).count <= 1
        return DialogSection {
            if row.isGroup {
                VerificationField(String(localized: "启用成员", table: "Rules"), "folder", row.members.filter(\.enabled).map(\.name).joined(separator: ", "))
                if editable && (scope != .init() || !port.isEmpty) {
                    DialogDivider()
                    let values = [process ?? "", scope.host, port, transport == .any ? "" : transport.rawValue]
                    VerificationField(String(localized: "验证范围", table: "Rules"), "scope", values.filter { !$0.isEmpty }.joined(separator: " · "))
                }
            } else {
                VerificationField(String(localized: "应用程序", table: "Rules"), "app", process ?? (apps.isEmpty ? String(localized: "任意应用", table: "Rules") : apps.joined(separator: ", ")),
                                  locked: editable && narrowing && fixedApp)
                DialogDivider()
                VerificationField(String(localized: "目标地址", table: "Rules"), "globe", editable && !scope.host.isEmpty ? scope.host : hosts.isEmpty ? String(localized: "任意地址", table: "Rules") : hosts)
                DialogDivider()
                VerificationField(String(localized: "端口与协议", table: "Rules"), "point.3.connected.trianglepath.dotted",
                                  (ports.isEmpty ? String(localized: "任意端口", table: "Rules") : ports) + (transport == .any ? "" : " · " + transport.rawValue),
                                  locked: editable && narrowing && Int(row.ports) != nil && row.transport != .any)
            }
            if editable && narrowing { scopeEditor(row, fixedApp: fixedApp) }
            DialogDivider()
            VerificationField(String(localized: "预期出口", table: "Rules"), outlet.symbol, outlet.displayTitle, outlet.detail)
        }
    }

    private func scopeEditor(_ row: PersonalRule, fixedApp: Bool) -> some View {
        let apps = Dictionary(grouping: suggestions.filter { VerificationScope($0).application != nil }, by: \.process.key)
        let hosts = Set(suggestions.filter { scope.application == nil || scope.application == $0.process.key }
            .map { VerificationScope($0).host }.filter { !$0.isEmpty }).sorted()
        let fixedPort = Int(row.ports) != nil
        return VStack(alignment: .leading) {
            if !fixedApp && !apps.isEmpty {
                Picker(String(localized: "应用程序", table: "Rules"), selection: $scope.application) {
                    Text(String(localized: "全部匹配应用", table: "Rules")).tag(nil as String?)
                    ForEach(apps.keys.sorted(), id: \.self) { key in Text(apps[key]?.first?.process.label ?? key).tag(Optional(key)) }
                }
            }
            if !hosts.isEmpty && hosts.count <= 5 {
                Picker(String(localized: "最近目标", table: "Rules"), selection: $scope.host) {
                    Text(String(localized: "全部匹配地址", table: "Rules")).tag("")
                    ForEach(hosts, id: \.self) { Text($0).tag($0) }
                    if !scope.host.isEmpty && !hosts.contains(scope.host) { Text(scope.host).tag(scope.host) }
                }.pickerStyle(.radioGroup)
            }
            HStack {
                TextField(String(localized: "域名或 IP（可选）", table: "Rules"), text: $scope.host)
                if hosts.count > 5 {
                    Menu(String(localized: "最近目标", table: "Rules")) {
                        Button(String(localized: "全部匹配地址", table: "Rules")) { scope.host = "" }
                        ForEach(hosts, id: \.self) { host in Button(host) { scope.host = host } }
                    }.fixedSize()
                }
                if !fixedPort { TextField(String(localized: "端口", table: "Rules"), text: $port).frame(width: 72) }
                if row.transport == .any {
                    Picker(String(localized: "协议", table: "Rules"), selection: $scope.transport) {
                        Text(String(localized: "任意协议", table: "Rules")).tag(PersonalRule.Transport.any)
                        Text("TCP").tag(PersonalRule.Transport.tcp)
                        Text("UDP").tag(PersonalRule.Transport.udp)
                    }.labelsHidden().fixedSize()
                }
            }
        }.controlSize(.regular)
    }
}

struct VerificationField: View {
    @Environment(\.wayline) private var theme
    let title: String
    let symbol: String
    let value: String
    let detail: String
    let locked: Bool
    init(_ title: String, _ symbol: String, _ value: String, _ detail: String = "", locked: Bool = false) {
        self.title = title
        self.symbol = symbol
        self.value = value
        self.detail = detail
        self.locked = locked
    }
    var body: some View {
        HStack(spacing: theme.metrics.small) {
            Text(title).foregroundStyle(theme.colors.muted).frame(width: 124, alignment: .leading)
            Image(systemName: symbol).foregroundStyle(symbol == VerificationButton.symbol ? theme.colors.mint : theme.colors.accent).frame(width: 20)
            Text(value).fontWeight(.medium).lineLimit(2).truncationMode(.middle).help(value)
            if !detail.isEmpty { Text(detail).foregroundStyle(theme.colors.muted).lineLimit(2).help(detail) }
            if locked {
                Spacer()
                Image(systemName: "lock").foregroundStyle(theme.colors.muted)
            }
        }
        .frame(minHeight: 22).accessibilityElement(children: .combine)
    }
}
