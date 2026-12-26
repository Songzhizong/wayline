import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

struct DNSDiagnostics: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: DNSModel
    @ViewState var domain: String
    let create: (DNSRule) -> Void
    @FocusState private var editingDomain: Bool
    @ViewState private var kind = "A"
    @ViewState private var compare = false
    @ViewState private var https = true
    @ViewState private var testing = false
    @ViewState private var request: Task<Void, Never>?
    @ViewState private var error: String?
    @ViewState private var rows = [DNSRecord]()
    @ViewState private var selected: UUID?
    @ViewState private var outletLabels = [String:String]()
    private var name: String { DNSSettings.clean(domain) }
    private var local: Bool { !name.isEmpty && model.settings.isProtected(name,network:model.network) }
    private var system: DNSHost? { model.systemHosts.first { $0.name == name } }

    var body: some View {
        DialogLayout(size: .editor, surfaceTint: theme.colors.page.opacity(0.68)) {
            DialogHeader(size: .editor, title: String(localized: "DNS 诊断", table: "DNS"),
                         subtitle: model.readOnly ? model.restriction : "", symbol: "waveform.path.ecg",
                         accessory: model.preview ? AnyView(Text("模拟 · 未接管网络", tableName: "Overview")
                            .font(theme.fonts.body).foregroundStyle(theme.colors.muted)) : nil)
        } content: {
            query
            if local {
                WaylineNotice(String(localized: "内网保护生效。只查询专用 DNS，不向公共服务器发送此域名。", table: "DNS"), kind: .info)
            } else {
                HStack(spacing: theme.metrics.section) {
                    DNSDiagnosticOption(title: String(localized: "明文查询本地 DNS", table: "DNS"),
                        explanation: String(localized: "同时向本地网络 DNS 明文查询此域名", table: "DNS"), isOn: $compare)
                    DNSDiagnosticOption(title: String(localized: "直连首个 IP 验证 HTTPS", table: "DNS"),
                        explanation: String(localized: "直连各结果的首个 IP，校验证书并请求 HTTPS 首页", table: "DNS"), isOn: $https)
                }
            }
            if let system {
                WaylineNotice(String(localized: "系统 Hosts 已固定地址 \(system.addresses)。使用系统解析的应用可能跳过下方结果。", table: "DNS"))
            }
            if let row = rows.first(where: { $0.id == selected }) ?? rows.first {
                VStack(alignment: .leading, spacing: theme.metrics.small) {
                    DNSComparison(rows: rows, selected: $selected)
                    verdict
                }
                details(row)
            }
        } footer: {
            DialogFooter(error: error) {
                HStack(spacing: theme.metrics.medium) {
                    Spacer()
                    Button { dismiss() } label: { Text("关闭").frame(minWidth: 56) }
                        .keyboardShortcut(.cancelAction)
                        .background(controlBackground)
                    Button(action: newRule) {
                        Label(String(localized: "创建分域规则", table: "DNS"), systemImage: "plus")
                            .foregroundStyle(theme.colors.accent)
                    }
                    .background(controlBackground)
                    .disabled(model.readOnly || testing || local || !DNSSettings.domain(name) || !name.contains("."))
                }
                .buttonStyle(.waylineSecondary).controlSize(.large)
            }
        }
        .onChange(of: model.probeContext) { reset() }
        .onChange(of: domain) { reset() }
        .onChange(of: kind) { reset() }
        .onChange(of: compare) { reset() }
        .onChange(of: https) { reset() }
        .onDisappear { reset() }
        .onAppear { model.refresh() }
    }

    private var controlBackground: some View {
        RoundedRectangle(cornerRadius: theme.metrics.buttonRadius).fill(theme.materials.dialogField)
    }

    private var query: some View {
        HStack(spacing: theme.metrics.medium) {
            WaylineField(symbol: "globe", focused: editingDomain) {
                TextField("域名", text: $domain, prompt: Text(verbatim: "example.org"))
                    .focused($editingDomain)
                    .onAppear { editingDomain = rows.isEmpty }
            }
            WaylinePicker(title: String(localized: "类型"), selection: $kind,
                          choices: [("A", "A · IPv4"), ("AAAA", "AAAA · IPv6")])
                .frame(width: 152).background(controlBackground)
            Button(action: run) {
                Label(rows.isEmpty ? String(localized: "开始诊断", table: "DNS") : String(localized: "重新诊断", table: "DNS"),
                      systemImage: "arrow.clockwise").frame(minWidth: 100)
            }
            .buttonStyle(.waylinePrimary).controlSize(.large).waylineLoading(testing)
            .keyboardShortcut(.defaultAction).disabled(model.readOnly || name.isEmpty)
        }
    }

    private func details(_ row: DNSRecord) -> some View {
        let attempts = row.probe?.attempts ?? []
        let paths = attempts.map { $0.path(labels: outletLabels) }
        let shared = Set(paths).count == 1 && Set(attempts.map(\.confirmed)).count == 1
        let builtIn = attempts.isEmpty && row.builtinRule == true && ["Hosts", "IPv6 已关闭"].contains(row.rule)
        let checkedHTTPS = row.status.contains("HTTPS 失败") || row.status.contains("TLS ✓")
        return VStack(alignment: .leading, spacing: theme.metrics.medium) {
            HStack(spacing: theme.metrics.medium) {
                Text("连接详情", tableName: "DNS").font(theme.fonts.section).fixedSize()
                Text(verbatim: row.diagnosticSource).foregroundStyle(theme.colors.muted)
                Spacer(minLength: 0)
                WaylineStatusBadge(.init(DNSRecord.statusTitle(row.status), row.diagnosticResult.tone),
                                   style: .inline, marker: .symbol).fixedSize()
                if !row.address.isEmpty {
                    Divider().frame(height: 14)
                    Text("TTL \(row.ttl) 秒", tableName: "DNS").monospacedDigit()
                        .foregroundStyle(theme.colors.muted).fixedSize()
                }
            }
            if !attempts.isEmpty || builtIn || checkedHTTPS {
                theme.listDivider
            }
            if builtIn {
                if row.rule == "Hosts" {
                    Text("命中 Hosts，未连接上游", tableName: "DNS")
                } else {
                    Text(row.ruleTitle)
                }
            }
            if shared, let first = attempts.first { outlet(first) }
            ForEach(attempts.indices, id: \.self) { index in
                let attempt = attempts[index]
                if !shared { outlet(attempt) }
                if attempts.count > 1 || !attempt.failure.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if attempts.count > 1 {
                            Text("第 \(index + 1) 次", tableName: "DNS").foregroundStyle(theme.colors.muted)
                        }
                        if !attempt.server.isEmpty && attempt.server != row.source { Text(attempt.server) }
                        let incomplete = ["cancelled", "unobserved"].contains(attempt.failure)
                        Text(attempt.failure.isEmpty ? String(localized: "成功") : attempt.failureTitle)
                            .foregroundStyle(incomplete ? theme.colors.muted :
                                (attempt.failure.isEmpty ? theme.colors.success : theme.colors.error))
                        Spacer(minLength: 0)
                        if attempt.failure != "unobserved" {
                            Text("\(attempt.ms) ms").monospacedDigit().fixedSize()
                        }
                    }
                }
            }
            if let web = row.probe?.https {
                Text("直连 HTTPS · \(web.failureTitle)", tableName: "DNS").foregroundStyle(theme.colors.error)
            }
            if checkedHTTPS {
                Text("仅测试 HTTPS 首页，未进行带登录态的 WebSocket 握手。", tableName: "DNS").foregroundStyle(theme.colors.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(.vertical, theme.metrics.medium).padding(.horizontal, theme.metrics.large)
        .waylineCardSurface(.dialogList)
    }

    private func outlet(_ attempt: DNSProbeAttempt) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(attempt.confirmed ? String(localized: "实际出口", table: "DNS") : String(localized: "尝试出口", table: "DNS"))
                .foregroundStyle(theme.colors.muted).fixedSize()
            Image(systemName: "point.3.connected.trianglepath.dotted").font(theme.fonts.fieldIcon).accessibilityHidden(true)
            Text(attempt.path(labels: outletLabels))
        }
    }

    @ViewBuilder private var verdict: some View {
        let baseline = compare ? rows.first { $0.transport == "UDP/TCP" && $0.builtinRule != true } : nil
        let secure = rows.filter { ["DoH","DoT","DoQ"].contains($0.transport) && $0.status.contains("TLS ✓") }
        if let baseline, baseline.status.contains("HTTPS 失败"), !secure.isEmpty,
           secure.allSatisfy({ Set($0.address.dnsWords).isDisjoint(with:baseline.address.dnsWords) }) {
            WaylineNotice(String(localized: "疑似 DNS 污染。本地 DNS 返回的地址无法完成 HTTPS 请求，加密 DNS 结果可连接。也可能是网络路径差异。", table: "DNS"))
        } else if rows.allSatisfy({ $0.address.isEmpty }) {
            WaylineNotice(String(localized: "未获取地址。请检查查询类型、出口、内网路由和上游可用性。", table: "DNS"))
        } else {
            Label(String(localized: "地址差异可能来自 CDN 调度，不能仅凭 IP 判断 DNS 污染。", table: "DNS"),
                  systemImage: "info.circle")
                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
    }
    private func newRule() {
        var rule = DNSRule()
        rule.domains = name; rule.name = name
        rule.server = model.settings.primary.first ?? ""
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for:.milliseconds(350))
            create(rule)
        }
    }
    private func reset() {
        request?.cancel()
        request = nil
        testing = false
        rows = []
        outletLabels = [:]
        selected = nil
        error = nil
    }

    private func run() {
        guard !testing else { return }
        editingDomain = false
        testing = true
        error = nil
        request = Task {
            defer { if !Task.isCancelled { testing = false; request = nil } }
            var servers = [DNSServer("policy",String(localized: "当前策略", table: "DNS"))]
            if compare { servers.append(DNSServer("baseline",String(localized: "本地 DNS", table: "DNS"))) }
            servers += model.settings.servers.filter { $0.enabled && ["DoH","DoT","DoQ"].contains($0.transport) }.prefix(12)
            do {
                let labels = DNSProbeReport.labels(routes: model.routes, outlets: model.outlets,
                                                   chainHops: model.local?.chainHops ?? [:])
                let result = try await model.probe(name, kind: kind, servers: servers, https: https)
                guard !Task.isCancelled else { return }
                outletLabels = labels
                rows = result
                selected = rows.first?.id
            } catch {
                guard !Task.isCancelled else { return }
                let reason = error is DNSIssue || error is DNSOutletUnavailable
                    ? error.localizedDescription : String(localized: "请检查解析策略和服务器。", table: "DNS")
                self.error = rows.isEmpty ? reason : String(localized: "诊断失败，仍显示上次结果。\(reason)", table: "DNS")
            }
        }
    }
}

extension DNSPage {
    /// Diagnostics append the optional HTTPS probe to the DNS result.
    nonisolated static func diagnosticStatus(_ result: String) -> WaylineStatus {
        let title = DNSRecord.statusTitle(result)
        if result == "NOERROR" { return .init(title, .success) }
        if result == "出口或服务器不可用" { return .init(String(localized: "不可用"), .error) }
        if result == "已保护" || result == "NXDOMAIN" { return .init(title, .warning) }
        guard result.hasPrefix("NOERROR · ") else { return .init(title, .error) }
        if result.hasSuffix("跳过 HTTPS") { return .init(title, .neutral) }
        if result.hasPrefix("NOERROR · TLS ✓ · HTTP "), let code = Int(result.suffix(3)) {
            return .init(title, (200..<400).contains(code) ? .success : .warning)
        }
        return .init(title, .error)
    }
}

private struct DNSDiagnosticOption: View {
    @Environment(\.wayline) private var theme
    let title: String
    let explanation: String
    @Binding var isOn: Bool
    @ViewState private var showingHelp = false

    var body: some View {
        HStack(spacing: 4) {
            Toggle(title, isOn: $isOn).waylineCheckbox()
            Button { showingHelp.toggle() } label: {
                Image(systemName: "info.circle").foregroundStyle(theme.colors.muted)
            }
            .buttonStyle(.waylineIcon).controlSize(.small)
            .accessibilityLabel(explanation).help(explanation)
            .popover(isPresented: $showingHelp) {
                WaylineHelpPopover(title: title) { Text(explanation) }
            }
        }
    }
}
