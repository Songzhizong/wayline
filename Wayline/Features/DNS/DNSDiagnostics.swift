import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

struct DNSDiagnostics: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let model: DNSModel
    @ViewState var domain: String
    let create: (DNSRule) -> Void
    @ViewState private var kind = "A"
    @ViewState private var compare = false
    @ViewState private var https = true
    @ViewState private var testing = false
    @ViewState private var request: Task<Void, Never>?
    @ViewState private var error: String?
    @ViewState private var rows = [DNSRecord]()
    @ViewState private var selected: UUID?
    private var name: String { DNSSettings.clean(domain) }
    private var local: Bool { !name.isEmpty && model.settings.isProtected(name,network:model.network) }
    private var system: DNSHost? { model.systemHosts.first { $0.name == name } }

    var body: some View {
        FrostDialog(size:.large,title:String(localized: "DNS 诊断", table: "DNS"),subtitle:String(localized: "对比解析结果和直连 HTTPS，检查系统 Hosts 覆盖。", table: "DNS"),symbol:"waveform.path.ecg",
                    error:error,enabled:!testing && !local && DNSSettings.domain(name) && name.contains("."),
                    cancelTitle:String(localized: "关闭"),cancel:{ dismiss() },primary:String(localized: "创建分域规则", table: "DNS"),submit: newRule) {
            HStack {
                WaylineTextField(title:String(localized: "域名"),text:$domain,prompt:"chatgpt.com",autofocus:true)
                WaylinePicker(title:String(localized: "类型"),selection:$kind,choices:[("A","A · IPv4"),("AAAA","AAAA · IPv6")]).frame(width:132)
                Button(rows.isEmpty ? String(localized: "开始诊断", table: "DNS") : String(localized: "重新诊断", table: "DNS"),systemImage:"arrow.clockwise",action:run)
                    .buttonStyle(.waylinePrimary).waylineLoading(testing).disabled(name.isEmpty)
            }
            if local { WaylineNotice(String(localized: "内网保护生效。只查询专用 DNS，不向公共服务器发送此域名。", table: "DNS"), kind: .info) }
            else {
                Toggle(String(localized: "同时向本地网络 DNS 明文查询此域名", table: "DNS"),isOn:$compare).waylineCheckbox()
                Toggle(String(localized: "直连各结果的首个 IP，校验证书并请求 HTTPS 首页", table: "DNS"),isOn:$https).waylineCheckbox()
            }
            if let system { WaylineNotice(String(localized: "系统 Hosts 已固定地址 \(system.addresses)。使用系统解析的应用可能跳过下方结果。", table: "DNS")) }
            if !rows.isEmpty {
                verdict
                Text("解析对比", tableName: "DNS").font(theme.fonts.section)
                ForEach(rows) { row in
                    Button { selected = row.id } label: {
                        HStack {
                            Text(row.source).frame(width:118,alignment:.leading)
                            Text(row.address.isEmpty ? "—" : row.address).frame(maxWidth:.infinity,alignment:.leading)
                            Text("\(row.ms) ms").monospacedDigit()
                            WaylineStatusBadge(DNSPage.diagnosticStatus(row.status), style: .text)
                                .frame(width: 162, alignment: .leading).help(DNSRecord.statusTitle(row.status))
                        }.padding(8).contentShape(Rectangle())
                    }.buttonStyle(.plain).background(selected == row.id ? theme.colors.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius:8))
                }
                if let row = rows.first(where: { $0.id == selected }) ?? rows.first {
                    Text("连接详情 · \(row.source)", tableName: "DNS").font(theme.fonts.section)
                    Text(row.address.isEmpty ? DNSRecord.statusTitle(row.status) : String(localized: "\(row.address)   ·   TTL \(row.ttl) 秒   ·   \(DNSRecord.statusTitle(row.status))", table: "DNS")).textSelection(.enabled)
                    Text("仅测试 HTTPS 首页，未进行带登录态的 WebSocket 握手。", tableName: "DNS").foregroundStyle(theme.colors.muted)
                }
            }
        }
        .onChange(of: domain) { reset() }
        .onChange(of: kind) { reset() }
        .onChange(of: compare) { reset() }
        .onChange(of: https) { reset() }
        .onDisappear { reset() }
        .onAppear { model.refresh() }
    }

    @ViewBuilder private var verdict: some View {
        let baseline = rows.first { $0.source == String(localized: "本地 DNS", table: "DNS") }
        let secure = rows.filter { ["DoH","DoT","DoQ"].contains($0.transport) && $0.status.contains("TLS ✓") }
        if let baseline, baseline.status.contains("HTTPS 失败"), !secure.isEmpty,
           secure.allSatisfy({ Set($0.address.dnsWords).isDisjoint(with:baseline.address.dnsWords) }) {
            WaylineNotice(String(localized: "疑似 DNS 污染。本地 DNS 返回的地址无法完成 HTTPS 请求，加密 DNS 结果可连接。也可能是网络路径差异。", table: "DNS"))
        } else if rows.allSatisfy({ $0.address.isEmpty }) {
            WaylineNotice(String(localized: "未获取地址。请检查查询类型、出口、内网路由和上游可用性。", table: "DNS"))
        } else { Text("不同地址可能来自 CDN 调度，仅凭 IP 差异无法判定 DNS 污染。", tableName: "DNS").foregroundStyle(theme.colors.muted) }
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
        selected = nil
        error = nil
    }

    private func run() {
        guard !testing else { return }
        testing = true
        error = nil
        request = Task {
            defer { if !Task.isCancelled { testing = false; request = nil } }
            var servers = [DNSServer("policy",String(localized: "当前策略", table: "DNS"))]
            if compare { servers.append(DNSServer("baseline",String(localized: "本地 DNS", table: "DNS"))) }
            servers += model.settings.servers.filter { $0.enabled && ["DoH","DoT","DoQ"].contains($0.transport) }.prefix(12)
            do {
                let result = try await model.probe(name, kind: kind, servers: servers, https: https)
                guard !Task.isCancelled else { return }
                rows = result
                selected = rows.first?.id
            } catch {
                guard !Task.isCancelled else { return }
                let reason = (error as? DNSIssue)?.localizedDescription ?? String(localized: "请检查解析策略和服务器。", table: "DNS")
                self.error = rows.isEmpty ? reason : String(localized: "诊断失败，仍显示上次结果。", table: "DNS") + reason
            }
        }
    }
}

extension DNSPage {
    /// Diagnostics append the optional HTTPS probe to the DNS result.
    static func diagnosticStatus(_ result: String) -> WaylineStatus {
        let title = DNSRecord.statusTitle(result)
        if result == "NOERROR" { return .init(title, .success) }
        if result == "已保护" || result == "NXDOMAIN" { return .init(title, .warning) }
        guard result.hasPrefix("NOERROR · ") else { return .init(title, .error) }
        if result.hasSuffix("跳过 HTTPS") { return .init(title, .neutral) }
        if result.hasPrefix("NOERROR · TLS ✓ · HTTP "), let code = Int(result.suffix(3)) {
            return .init(title, (200..<400).contains(code) ? .success : .warning)
        }
        return .init(title, .error)
    }
}
