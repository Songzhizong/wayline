import SwiftUI
import WaylineApplication
import WaylineDomain

struct VerificationButton: View {
    static let title = String(localized: "验证分流", table: "Rules")
    static let symbol = "checkmark.circle"
    let perform: () -> Void
    var body: some View {
        Button(action: perform) {
            ViewThatFits(in: .horizontal) {
                Label(Self.title, systemImage: Self.symbol).fixedSize()
                Image(systemName: Self.symbol)
            }
        }.buttonStyle(.waylineSecondary).controlSize(.regular)
            .accessibilityLabel(Self.title).help(Self.title)
    }
}

struct VerificationDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let request: VerificationRequest
    let missing: Set<UUID>
    var filtering = false
    let navigate: (VerificationCheck.Action, VerificationRequest) -> Void
    @ViewState private var run: VerificationRun?
    @ViewState private var comparison: VerificationComparison?
    @ViewState private var scopeReset = false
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
        if let comparison { return isCurrent(comparison) }
        if run != nil { return true }
        if case .wait = check.action { return false }
        if check.action != nil { return true }
        guard port.isEmpty || (1...65535).contains(Int(port) ?? 0) else { return false }
        var selected = scope
        selected.port = Int(port)
        return selected == .init() || selected.fits(check.rule, processes: suggestions.map(\.process))
    }

    private var success: Bool { run?.evidence.result == .confirmed && run?.check.rule.isGroup == false }
    private var preceding: VerificationComparison? {
        guard let run, run.evidence.result == .mismatch, run.current(model),
              let example = member.flatMap({ run.evidence.memberExamples[$0] }) ?? run.evidence.example else { return nil }
        return run.comparison(for: example)
    }

    var body: some View {
        let current = check
        let enabled = canStart(current)
        FrostDialog(size: .large, title: String(localized: "分流验证", table: "Rules"), subtitle: current.rule.name,
                    symbol: VerificationButton.symbol,
                    icon: AnyView(RoutingGlyph.verification.image), tint: theme.colors.mint, helpContent: AnyView(help),
                    leadingAction: AnyView(leading), enabled: enabled,
                    cancelTitle: cancelTitle,
                    cancel: cancel, primary: primary(current), submit: submit) {
            if preview { Text(String(localized: "模拟预览 · 未接管网络", table: "Rules")).foregroundStyle(theme.colors.muted) }
            if let comparison {
                compare(comparison)
            } else if let run {
                VerificationResults(model: model, run: run, details: $details, member: $member, compared: $comparison,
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
            if request.invalidScope {
                scopeReset = true
            } else if let selected = request.initialScope(for: current.rule) {
                suggestions = [request.seed].compactMap { $0 }
                scope = selected
                port = selected.port.map(String.init) ?? ""
            } else if request.seed != nil || (request.scope ?? .init()) != .init() {
                scopeReset = true
            }
        }
        .task(id: run.map(ObjectIdentifier.init)) { if let run { await run.monitor(model) } }
        .onDisappear { if let run, model.local?.verification === run { model.local?.verification = nil } }
    }

    private func open(_ action: VerificationCheck.Action) {
        // A blocked preflight has no editable scope. Recheck the original choice after repair.
        if run == nil, check.issue != nil, scopeReset {
            navigate(action, request)
            return
        }
        var selected = run?.evidence.scope ?? scope
        if run == nil { selected.port = Int(port) }
        let seed = suggestions.first { $0.process.key == selected.application }
        // Preflight comparisons can be opened while a port is still incomplete.
        // Never silently widen that filter on return.
        let invalidPort = run == nil && !port.isEmpty && selected.port == nil
        navigate(action, VerificationRequest(id: request.id, seed: seed, scope: selected, invalidScope: invalidPort))
    }

    private func isCurrent(_ pair: VerificationComparison) -> Bool {
        if let run { return run.current(model) }
        guard let current = check.comparison else { return false }
        return current.earlier == pair.earlier && current.current == pair.current
    }

    @ViewBuilder private func compare(_ pair: VerificationComparison) -> some View {
        if isCurrent(pair) {
            RuleComparison(model: model, rows: run?.rules ?? model.personal.value.editableRules,
                           earlier: pair.earlier, current: pair.current, evidence: pair.evidence, observed: pair.observed,
                           embedded: true, edit: { open(.edit(pair.current.id)) },
                           clearFilter: filtering ? { open(.locate(pair.current.id)) } : nil,
                           promote: { open(.promote($0)) })
        } else {
            WaylineNotice(String(localized: "规则或运行配置已变化，请返回并重新验证。", table: "Rules"))
        }
    }

    private var help: some View {
        WaylineHelpPopover(title: String(localized: "分流验证", table: "Rules")) {
            Text("只观察开始后由内核记录的新连接。短连接、被拒绝的请求或未进入代理的流量可能不会出现在快照中。策略组按经过的组判断，代理链按链身份判断，不能证明每一跳或网站可用。", tableName: "Rules")
        }
    }

    @ViewBuilder private var leading: some View {
        if comparison == nil, let run {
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
        if comparison != nil { return String(localized: "定位前序规则", table: "Rules") }
        if observing { return String(localized: "结束并查看结果", table: "Rules") }
        if success { return String(localized: "完成") }
        if let preceding {
            return preceding.earlier.supportsQuickBlock || filtering ? String(localized: "对照规则", table: "Rules")
                : String(localized: "对照并调整顺序", table: "Rules")
        }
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
        if comparison != nil {
            return run == nil ? String(localized: "返回准备验证", table: "Rules") : String(localized: "返回验证结果", table: "Rules")
        }
        if observing { return nil }
        if success { return nil }
        if narrowing { return String(localized: "收起", table: "Rules") }
        return String(localized: "关闭")
    }

    private func cancel() {
        if comparison != nil { comparison = nil }
        else if observing { run?.finish(model) }
        else if narrowing { narrowing = false }
        else { dismiss() }
    }

    private func submit() {
        if let comparison {
            if isCurrent(comparison) { open(.locate(comparison.earlier.id)) }
            return
        }
        if let run {
            if observing { run.finish(model); return }
            if success { dismiss(); return }
            if let preceding { comparison = preceding; return }
            if run.evidence.result == .unknown && !details && run.evidence.counts.total > 0 { details = true; return }
            let again = run.evidence.result == .empty && run.current(model)
            prepare()
            if !again { return }
        }
        let current = VerificationCheck(model, request: request, missing: missing)
        if let action = current.action { open(action); return }
        guard canStart(current) else { return }
        narrowing = false
        scopeReset = false
        scope.port = Int(port)
        run = VerificationRun(current, model: model, scope: scope)
    }

    private func prepare(narrow: Bool = false) {
        run = nil
        if scope != .init(), !scope.fits(check.rule, processes: suggestions.map(\.process)) {
            resetScope()
            scopeReset = true
        }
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
                    VerificationField(String(localized: "受影响规则", table: "Rules"), row.isGroup ? .ruleGroup : .rule, row.name)
                    DialogDivider()
                }
                VerificationField(String(localized: "预期出口", table: "Rules"), check.outlet.glyph, check.outlet.displayTitle, check.outlet.detail)
                if let status = model.local?.status {
                    DialogDivider()
                    VerificationField(String(localized: "正在运行", table: "Rules"), "clock", model.label(status.profile), status.since.formatted())
                }
            }
            if check.invalidOutlet {
                Text("已保留原出口，不会自动改为直连。", tableName: "Rules")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            } else if let failure = model.ruleFailure, failure.id != check.rule.id {
                Text("修复「\(failure.name)」后，再验证「\(check.rule.name)」。", tableName: "Rules")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        } else {
            if let affected = check.unavailable {
                WaylineNotice(String(localized: "应用已移动或不可用，请重新绑定。", table: "Rules"), title: affected.name) {
                    Button(String(localized: "编辑规则", table: "Rules")) { open(.edit(affected.id)) }.buttonStyle(.link)
                }
            }
            if let overlap = check.overlap, let pair = check.comparison {
                WaylineNotice(overlap, kind: pair.evidence == .complete ? .warning : .info, title: pair.earlier.name) {
                    Button(String(localized: "对照规则", table: "Rules")) { comparison = pair }.buttonStyle(.waylineSecondary)
                }
            } else if check.unavailable == nil {
                WaylineNotice(String(localized: "仅观察新连接，不会修改规则、切换出口或断开已有连接。", table: "Rules"), kind: .info,
                              title: preview ? String(localized: "模拟规则已就绪", table: "Rules") : String(localized: "规则已应用", table: "Rules"))
            }
            if scopeReset {
                WaylineNotice(String(localized: "原验证范围不再适用，已恢复为全部匹配条件。请核对后开始。", table: "Rules"), kind: .info)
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
                conditions(check.rule, outlet: check.outlet)
            }
            if !validScope {
                WaylineNotice(String(localized: "请填写规则范围内的单个域名或 IP、端口与协议。", table: "Rules"))
            } else {
                Label(instruction(check.rule), systemImage: "info.circle")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }

    private func instruction(_ rule: PersonalRule) -> String {
        let app = suggestions.first { $0.process.key == scope.application }?.process.label
            ?? (rule.applications.count == 1 ? RuleMatchSummary(rule).applications : nil)
        if let app {
            return String(localized: "开始后，请回到 \(app) 重新访问目标。只观察接下来 60 秒内的新连接。", table: "Rules")
        }
        return String(localized: "开始后，请回到原应用重试操作。只观察接下来 60 秒内的新连接。", table: "Rules")
    }

    private func conditions(_ row: PersonalRule, outlet: RuleOutlet) -> some View {
        let apps = RuleMatchSummary(row).apps.map(\.displayValue)
        let hosts = row.hasServices ? row.serviceSummary(model.personal.value.services) : row.addresses.joined(separator: ", ")
        let process = scope.application.flatMap { key in suggestions.first { $0.process.key == key }?.process.label }
        let transport = scope.transport != .any ? scope.transport : row.transport
        let ports = !port.isEmpty ? port : row.ports
        let fixedApp = apps.count == 1 && scope.application == nil && (row.processPatterns ?? []).isEmpty
            && Set(suggestions.map(\.process.key)).count <= 1
        return DialogSection {
            if row.isGroup {
                VerificationField(String(localized: "启用成员", table: "Rules"), .ruleGroup, row.members.filter(\.enabled).map(\.name).joined(separator: ", "))
                if (scope != .init() || !port.isEmpty) {
                    DialogDivider()
                    let values = [process ?? "", scope.host, port, transport == .any ? "" : transport.rawValue]
                    VerificationField(String(localized: "验证范围", table: "Rules"), "scope", values.filter { !$0.isEmpty }.joined(separator: " · "))
                }
            } else {
                VerificationField(String(localized: "应用程序", table: "Rules"), "app", process ?? (apps.isEmpty ? String(localized: "任意应用", table: "Rules") : apps.joined(separator: ", ")),
                                  locked: narrowing && fixedApp)
                DialogDivider()
                VerificationField(String(localized: "目标地址", table: "Rules"), "globe", !scope.host.isEmpty ? scope.host : hosts.isEmpty ? String(localized: "任意地址", table: "Rules") : hosts)
                DialogDivider()
                VerificationField(String(localized: "端口与协议", table: "Rules"), "point.3.connected.trianglepath.dotted",
                                  (ports.isEmpty ? String(localized: "任意端口", table: "Rules") : ports) + (transport == .any ? "" : " · " + transport.rawValue),
                                  locked: narrowing && Int(row.ports) != nil && row.transport != .any)
            }
            if narrowing { scopeEditor(row, fixedApp: fixedApp) }
            DialogDivider()
            VerificationField(String(localized: "预期出口", table: "Rules"), outlet.glyph, outlet.displayTitle, outlet.detail)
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
    let glyph: RoutingGlyph
    let value: String
    let detail: String
    let locked: Bool
    let warning: Bool
    init(_ title: String, _ symbol: String, _ value: String, _ detail: String = "", locked: Bool = false, warning: Bool = false) {
        self.init(title, .system(symbol), value, detail, locked: locked, warning: warning)
    }

    init(_ title: String, _ glyph: RoutingGlyph, _ value: String, _ detail: String = "", locked: Bool = false, warning: Bool = false) {
        self.title = title
        self.glyph = glyph
        self.value = value
        self.detail = detail
        self.locked = locked
        self.warning = warning
    }
    var body: some View {
        HStack(spacing: theme.metrics.small) {
            Text(title).foregroundStyle(theme.colors.muted).frame(width: 124, alignment: .leading)
            glyph.icon(18)
                .foregroundStyle(warning ? theme.colors.warning : glyph == .system("checkmark.circle.fill") ? theme.colors.success : theme.colors.muted)
                .frame(width: 20)
            Text(value).fontWeight(.medium).lineLimit(2).truncationMode(.middle).help(value)
                .foregroundStyle(warning ? theme.colors.warning : theme.colors.ink)
            if !detail.isEmpty { Text(detail).foregroundStyle(theme.colors.muted).lineLimit(2).help(detail) }
            if locked {
                Spacer()
                Image(systemName: "lock").foregroundStyle(theme.colors.muted)
            }
        }
        .frame(minHeight: 22).accessibilityElement(children: .combine)
    }
}
