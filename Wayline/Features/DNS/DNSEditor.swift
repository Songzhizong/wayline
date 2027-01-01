import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

struct DNSEditor: View {
    @Environment(\.wayline) var theme
    @Environment(\.dismiss) var dismiss
    let model: DNSModel
    let panel: DNSPanel
    @ViewState var draft: DNSSettings
    @ViewState var server = DNSServer()
    @ViewState private var choosingOutlet = false
    @ViewState private var outletTests = DNSOutletMeasurements()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState var host = DNSHost()
    @ViewState var rule = DNSRule()
    @ViewState var section = "保护与解析"
    @ViewState var expiry = "长期"
    @ViewState var duration = "3600"
    @ViewState var until = Date.now.addingTimeInterval(3600)
    @ViewState var error: String?
    @ViewState var result = ""
    @ViewState private var testTask: Task<Void, Never>?
    private var testing: Bool { testTask != nil }
    @ViewState private var saving = false
    @ViewState var example = ""
    var colors: WaylineTheme.Palette { theme.colors }
    var labels: [String:String] { Dictionary(uniqueKeysWithValues: draft.servers.map { ($0.id,$0.name + ($0.enabled ? "" : String(localized: "（已停用）", table: "DNS"))) }) }

    init(model: DNSModel, panel: DNSPanel) {
        self.model = model
        self.panel = panel
        _draft = .init(initialValue: model.settings)
        switch panel {
        case .advanced(let name): _section = .init(initialValue: name)
        case .server(let item): _server = .init(initialValue: item)
        case .host(let item):
            _host = .init(initialValue: item)
            if item.expiry != 0 {
                _expiry = .init(initialValue: "指定时间")
                _until = .init(initialValue: Date(timeIntervalSince1970: item.expiry))
            }
        case .rule(let item): _rule = .init(initialValue: item)
        default: break
        }
    }

    var body: some View {
        Group {
            if case .server = panel {
                // Keep the editor as the sheet's sizing view so search, progress
                // and empty states never move or resize the attached sheet.
                editor
                    .disabled(choosingOutlet)
                    .allowsHitTesting(!choosingOutlet)
                    .accessibilityHidden(choosingOutlet)
                    .opacity(choosingOutlet ? 0 : 1)
                    .offset(x: choosingOutlet && !reduceMotion ? -24 : 0)
                    .overlay {
                        if choosingOutlet {
                            DNSOutletPanel(model: model, draft: draft, server: $server, tests: outletTests) {
                                choosingOutlet = false
                            }
                            .transition(.offset(x: 36).combined(with: .opacity))
                        }
                    }
                    .clipped()
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: choosingOutlet)
            } else {
                editor
            }
        }
        .onAppear { model.refresh(); model.reloadHosts() }
        .onChange(of: model.probeContext) { cancelTest() }
        .onChange(of: model.readOnly) { _, locked in
            if locked { choosingOutlet = false; outletTests.stop(reset: true) }
        }
        .onDisappear { cancelTest() }
    }

    private var editorSize: DialogSize {
        if case .server = panel { return .editor }
        return .large
    }

    private var editor: some View {
        FrostDialog(size: editorSize, title: editorTitle, subtitle: model.readOnly ? model.restriction : subtitle, symbol: symbol,
                    icon: editorIcon,
                    leadingAction: resetAction,
                    error: error,busy: testing || saving,enabled: !model.readOnly,shortcut: .save,cancel: { dismiss() },primary: String(localized: "保存"),submit: save) {
            switch panel {
            case .advanced: advanced
            case .policy: policy.disabled(model.readOnly)
            case .server: serverForm.disabled(model.readOnly)
            case .rule: ruleForm.disabled(model.readOnly)
            case .host: hostForm.disabled(model.readOnly)
            default: EmptyView()
            }
        }
    }

    private var editorTitle: String {
        switch panel {
        case .server(let item):
            draft.server(item.id) == nil ? String(localized: "添加服务器") : String(localized: "编辑 DNS 服务器", table: "DNS")
        case .rule(let item):
            draft.rules.contains { $0.id == item.id } ? String(localized: "编辑分域规则", table: "DNS") : String(localized: "添加规则")
        case .host(let item):
            draft.hosts.contains { $0.id == item.id } ? String(localized: "编辑 Hosts 映射", table: "DNS") : String(localized: "添加映射", table: "DNS")
        default: panel.title
        }
    }

    private var editorIcon: AnyView? {
        switch panel {
        case .server: AnyView(RoutingGlyph.dnsServer.image)
        case .advanced, .policy, .rule: nil
        default: AnyView(RoutingGlyph.globe.image)
        }
    }

    private var symbol: String {
        switch panel {
        case .advanced: "slider.horizontal.3"
        case .policy: "square.3.layers.3d"
        case .server: "server.rack"
        case .rule: "point.3.connected.trianglepath.dotted"
        default: "globe"
        }
    }
    private var subtitle: String {
        switch panel {
        case .server: String(localized: "按服务器设置协议和查询出口。", table: "DNS")
        case .rule: String(localized: "规则按顺序匹配，内网保护优先。", table: "DNS")
        case .host: String(localized: "仅在 Wayline 中生效，不修改系统 Hosts。", table: "DNS")
        case .policy: String(localized: "应用于未命中分域规则的查询。", table: "DNS")
        default: String(localized: "保存后更新运行中的解析服务。", table: "DNS")
        }
    }

    private func configuration() throws -> DNSSettings {
        var next = draft
        next.record = model.settings.record // The recording switch commits independently.
        func upsert<T: Identifiable>(_ item: T, into items: inout [T]) {
            if let i = items.firstIndex(where: { $0.id == item.id }) { items[i] = item }
            else { items.append(item) }
        }
        switch panel {
        case .server:
            upsert(server,into: &next.servers)
        case .rule:
            upsert(rule,into: &next.rules)
        case .host:
            var item = host
            item.name = DNSSettings.clean(host.name)
            item.expiry = expiry == "长期" ? 0 : expiry == "临时" ? Date.now.timeIntervalSince1970 + (Double(duration) ?? 3600) : until.timeIntervalSince1970
            guard !item.expired || !item.enabled else { throw DNSIssue(String(localized: "请设置将来的到期时间。", table: "DNS")) }
            upsert(item,into: &next.hosts)
        default: break
        }
        return next
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await model.apply(configuration()); dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }

    func segments(_ name: String,_ selection: Binding<String>,_ values: [String],_ labels: [String:String] = [:]) -> some View {
        WaylineSegments(title: name,values: values,selection: selection,label: { labels[$0] ?? NSLocalizedString($0, comment: "") }) {
            Text(labels[$0] ?? NSLocalizedString($0, comment: ""))
        }
    }
    func hint(_ text: String) -> some View {
        Text(text).font(theme.fonts.compactBody).foregroundStyle(colors.muted).fixedSize(horizontal: false,vertical: true)
    }
    func setting<Content: View>(_ title: String, inline: Bool = true, @ViewBuilder control: @escaping () -> Content) -> some View {
        WaylineFormField(title: title, inline: inline) {
            if inline { Spacer(minLength: 0) }
            control().frame(width: inline ? 316 : nil)
        }
    }

    func serverPicker(_ title: String, _ binding: Binding<String>, empty: String? = nil, inline: Bool = true) -> some View {
        let names = labels
        let current = binding.wrappedValue
        return setting(title, inline: inline) {
            WaylinePickerMenu(style: inline ? .compact : .standard, fillsWidth: true) {
                Picker(title, selection: binding) {
                    if let empty { Text(empty).tag("") }
                    ForEach(draft.servers) { item in
                        Text(verbatim: names[item.id] ?? item.name).tag(item.id)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                if let item = draft.server(current) {
                    DNSServerIcon(server: item)
                    Text(verbatim: names[current] ?? item.name)
                    if inline {
                        Text(item.transport).foregroundStyle(colors.muted).font(theme.fonts.compactBody)
                    }
                } else {
                    Text(current.isEmpty ? empty ?? String(localized: "请选择") : current)
                }
            }.accessibilityLabel(title).disabled(draft.servers.isEmpty && empty == nil)
        }
    }

    private func identity(_ title: String, name: Binding<String>, enabled: Binding<Bool>) -> some View {
        WaylineFormField(title: title, inline: true) {
            WaylineTextField(title: title, text: name, autofocus: true)
            Toggle("启用", isOn: enabled).waylineSwitch().fixedSize()
        }
    }

    private func entries(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.formLabelGap) {
            HStack {
                Text(title).font(theme.fonts.formLabel)
                WaylineCountBadge(text.wrappedValue.dnsWords.count, size: .compact)
            }
            WaylineTextField(title: title, text: text, prompt: prompt, kind: .multiline)
        }
    }

    private func routePicker(_ binding: Binding<String>, inherit: Bool = false) -> some View {
        let paths = model.outlets
        var options = (inherit ? [""] : []) + ["direct","main"] + paths.keys.sorted()
        if !options.contains(binding.wrappedValue) { options.append(binding.wrappedValue) }
        var names = paths
        names["direct"] = String(localized: "直连"); names["main"] = String(localized: "跟随主要出口"); names[""] = String(localized: "跟随服务器")
        if names[binding.wrappedValue] == nil { names[binding.wrappedValue] = String(localized: "出口不可用") }
        return OutletPicker(title: String(localized: "查询出口", table: "DNS"), selection: binding,
                            choices: options.map { ($0, names[$0] ?? String(localized: "出口不可用")) }, local: model.local)
    }
    @ViewBuilder private var serverForm: some View {
        identity(String(localized: "名称"), name: $server.name, enabled: $server.enabled)
        WaylineFormField(title: String(localized: "解析协议", table: "DNS")) {
            segments(String(localized: "协议"), $server.transport, ["UDP","TCP","DoH","DoT","DoQ"])
        }
        DialogField(title:String(localized: "服务地址", table: "DNS"),text:$server.address,prompt:server.transport == "DoH" ? "https://dns.example.com/dns-query" : String(localized: "主机或 IP，可带端口", table: "DNS"))
        DNSOutletPicker(model: model, server: server, tests: outletTests, open: $choosingOutlet)
        if let issue = model.personalOutletIssue(server.route) {
            WaylineNotice(issue, kind: .error)
        } else if !model.preview, model.local?.status == nil, !["main", "direct"].contains(server.route) {
            hint(String(localized: "使用此节点需运行本地代理。", table: "DNS"))
        }
        DialogField(title:String(localized: "引导地址（可选）", table: "DNS"),text:$server.bootstrap,prompt:String(localized: "IP 地址，多个用空格分隔", table: "DNS"))
        hint(String(localized: "填入 IP 可跳过引导查询，TLS 仍校验证书。UDP 和 DoQ 仅支持直连。", table: "DNS"))
        if ["TCP","UDP"].contains(server.transport) {
            WaylineNotice(String(localized: "明文查询可能受污染。仅在允许普通 DNS 时可用于解析，测速会直接测试该协议。", table: "DNS"))
        }
        testBar(String(localized: "测试解析", table: "DNS")) {
            let data = try configuration()
            if model.outlets[server.route] == nil, model.catalogOutletName(server.route) != nil {
                var sample: DNSOutletMeasurements.Sample?
                try await model.measure([server.route], server: server, config: data) { _, row in
                    sample = .init(row, issue: model.personalOutletIssue(server.route))
                }
                if let ms = sample?.ms { return "NOERROR · \(ms) ms" }
                return sample?.detail ?? String(localized: "失败")
            }
            let rows = try await model.probe("example.com", servers: [server], draft: data, testingServers: true)
            return rows.first.map { "\(DNSRecord.statusTitle($0.status)) · \($0.ms) ms" } ?? String(localized: "测试失败", table: "DNS")
        }
        .onChange(of: server) { cancelTest() }
    }
    @ViewBuilder private var ruleForm: some View {
        identity(String(localized: "名称"), name: $rule.name, enabled: $rule.enabled)
        segments(String(localized: "匹配方式"),$rule.kind,["exact","suffix","glob","set"],dnsKinds)
        entries(rule.kind == "set" ? String(localized: "内联后缀规则集", table: "DNS") : String(localized: "匹配域名", table: "DNS"),text:$rule.domains,prompt:String(localized: "每行一个域名", table: "DNS"))
        if rule.kind == "glob" { hint(String(localized: "用 * 匹配任意长度的字符，? 匹配单个字符。", table: "DNS")) }
        DialogSection {
            HStack(spacing: theme.metrics.medium) {
                serverPicker(String(localized: "DNS 服务器", table: "DNS"), $rule.server, inline: false)
                routePicker($rule.route, inherit: true)
            }
            serverPicker(String(localized: "解析失败时", table: "DNS"), $rule.backup, empty: String(localized: "返回失败", table: "DNS"))
            hint(String(localized: "只有指定的备用服务器会收到重试。不会回退到系统 DNS。", table: "DNS"))
        }
        DialogField(title:String(localized: "匹配预览"),text:$example,prompt:String(localized: "输入测试域名，不发起查询", table: "DNS"))
        if !example.isEmpty {
            if draft.isProtected(example,network:model.network) { WaylineNotice(String(localized: "内网保护优先。", table: "DNS"), kind: .info) }
            else if rule.matches(example) {
                Label(String(localized: "命中当前规则", table: "DNS"), systemImage: "checkmark.circle").foregroundStyle(colors.success)
            } else { hint(String(localized: "未命中当前规则", table: "DNS")) }
        }
    }
    @ViewBuilder private var hostForm: some View {
        identity(String(localized: "域名"), name: $host.name, enabled: $host.enabled)
        entries(String(localized: "IP 地址"),text:$host.addresses,prompt:String(localized: "IPv4 或 IPv6，每行一个地址", table: "DNS"))
        WaylineFormField(title: String(localized: "有效期")) {
            segments(String(localized: "有效期"), $expiry, ["长期","临时","指定时间"])
        }
        if expiry == "临时" {
            DialogPicker(title:String(localized: "生效时长", table: "DNS"),selection:$duration,choices:["900","3600","86400"],labels:["900":String(localized: "15 分钟"),"3600":String(localized: "1 小时"),"86400":String(localized: "24 小时")])
        } else if expiry == "指定时间" { DatePicker("到期时间",selection:$until) }
        DialogField(title:String(localized: "备注"),text:$host.note)
        if model.systemHosts.contains(where: { $0.name == DNSSettings.clean(host.name) }) { WaylineNotice(String(localized: "该域名已有系统 Hosts 映射，应用可能优先读取系统记录。", table: "DNS")) }
        if !host.name.isEmpty && draft.isProtected(host.name,network:model.network) { WaylineNotice(String(localized: "内网保护优先，此映射不会覆盖内网 DNS。", table: "DNS")) }
        testBar(String(localized: "测试 HTTPS", table: "DNS")) {
            let data = try configuration()
            guard host.enabled else { throw DNSIssue(String(localized: "请先启用映射。", table: "DNS")) }
            let kind = host.addresses.dnsWords.allSatisfy { $0.contains(":") } ? "AAAA" : "A"
            let rows = try await model.probe(host.name,kind:kind,servers:[DNSServer("policy")],https:true,draft:data)
            return rows.first.map { DNSRecord.statusTitle($0.status) } ?? String(localized: "测试失败", table: "DNS")
        }
        .onChange(of: host) { cancelTest() }
    }
    private func cancelTest() {
        testTask?.cancel()
        testTask = nil
        result = ""
    }

    @ViewBuilder private func testBar(_ title:String, run: @escaping @MainActor () async throws -> String) -> some View {
        Divider()
        HStack {
            Text(result).foregroundStyle(colors.muted)
            Spacer()
            Button(title,systemImage:"arrow.clockwise") {
                guard !testing else { return }
                error = nil
                result = ""
                testTask = Task {
                    defer { if !Task.isCancelled { testTask = nil } }
                    do {
                        let value = try await run()
                        if !Task.isCancelled { result = value }
                    } catch {
                        if !Task.isCancelled { self.error = error.localizedDescription }
                    }
                }
            }.buttonStyle(.waylineSecondary).waylineLoading(testing)
        }
    }
}
