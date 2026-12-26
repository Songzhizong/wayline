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
    @ViewState private var https = DNSHTTPSMode.off
    @ViewState private var checks = [String: DNSProbeAttempt]()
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
                    Divider().frame(height: 16)
                    Text("HTTPS 验证", tableName: "DNS").fixedSize()
                    WaylineSegments(title: String(localized: "HTTPS 验证", table: "DNS"),
                                    values: DNSHTTPSMode.allCases, selection: $https, label: { $0.title }) {
                        Text($0.title)
                    }
                    .controlSize(.small)
                    .frame(maxWidth: 368)
                    .help(String(localized: "跟随分流使用当前代理规则，直连验证直接连接目标 IP。两种方式都用原域名校验证书。", table: "DNS"))
                }
            }
            if let system {
                WaylineNotice(String(localized: "系统 Hosts 已固定地址 \(system.addresses)。使用系统解析的应用可能跳过下方结果。", table: "DNS"))
            }
            if let row = rows.first(where: { $0.id == selected }) ?? rows.first {
                let summary = DNSComparisonSummary(rows)
                VStack(alignment: .leading, spacing: theme.metrics.small) {
                    DNSComparison(rows: rows, summary: summary, selected: $selected)
                    details(row)
                }
                if summary.targets.isEmpty {
                    WaylineNotice(String(localized: "未获取地址。请检查查询类型、出口、内网路由和上游可用性。", table: "DNS"))
                } else if https != .off && !protectedResult {
                    DNSHTTPSComparison(mode: https, targets: summary.targets, results: checks, testing: testing)
                } else if rows.count > 1 {
                    Label(String(localized: "地址差异可能来自 CDN 调度，不能仅凭 IP 判断 DNS 污染。", table: "DNS"),
                          systemImage: "info.circle").font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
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
        return VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack(spacing: theme.metrics.medium) {
                if shared, let first = attempts.first {
                    outlet(first)
                } else if builtIn {
                    if row.rule == "Hosts" {
                        Text("命中 Hosts，未连接上游", tableName: "DNS")
                    } else {
                        Text(row.ruleTitle)
                    }
                } else {
                    Text(verbatim: row.diagnosticSource)
                }
                Spacer(minLength: 0)
                if !row.address.isEmpty {
                    Text("TTL \(row.ttl) 秒", tableName: "DNS").monospacedDigit()
                        .foregroundStyle(theme.colors.muted).fixedSize()
                }
            }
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
        }
        .font(theme.fonts.body)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    private func outlet(_ attempt: DNSProbeAttempt) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(attempt.confirmed ? String(localized: "实际出口", table: "DNS") : String(localized: "尝试出口", table: "DNS"))
                .foregroundStyle(theme.colors.muted).fixedSize()
            Image(systemName: "point.3.connected.trianglepath.dotted").font(theme.fonts.fieldIcon).accessibilityHidden(true)
            Text(attempt.path(labels: outletLabels))
        }
    }

    private var protectedResult: Bool {
        local || rows.contains { $0.builtinRule == true && $0.rule == "内网保护" }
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
        checks = [:]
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
                let result = try await model.probe(name, kind: kind, servers: servers)
                guard !Task.isCancelled else { return }
                outletLabels = labels
                rows = result
                selected = rows.first?.id
                checks = [:]
                guard https != .off, !protectedResult else { return }
                do {
                    let addresses = DNSComparisonSummary(result).targets.map(\.ip)
                    try await model.verifyHTTPS(name, addresses: addresses, mode: https) { ip, check in
                        checks[ip] = check
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = (error as? DNSIssue)?.localizedDescription
                        ?? String(localized: "HTTPS 验证未完成，请检查代理和网络后重试。", table: "DNS")
                }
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
    nonisolated static func diagnosticStatus(_ result: String) -> WaylineStatus {
        let title = DNSRecord.statusTitle(result)
        if result == "NOERROR" { return .init(title, .success) }
        if result == "出口或服务器不可用" { return .init(String(localized: "不可用"), .error) }
        if result == "已保护" || result == "NXDOMAIN" { return .init(title, .warning) }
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
