import SwiftUI
import WaylineDomain
import WaylineApplication

struct PersonalListHeader: View {
    @Environment(\.wayline) private var theme
    let page: PersonalPage
    let count: Int
    let present: (PersonalAction) -> Void

    private var summary: String {
        switch page {
        case .servers: String(localized: "\(count) 台服务器 · 跨配置使用", table: "Proxies")
        case .chains: String(localized: "\(count) 条代理链 · 跨配置使用", table: "Proxies")
        }
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                HStack {
                    page.icon(size: 20)
                    Text(page.localizedTitle)
                }.font(theme.fonts.contentTitle)
                Text(summary).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
            Spacer()
            Button(page.add, systemImage: "plus") { present(page.create) }
                .buttonStyle(.waylinePrimary).controlSize(.large)
        }
    }
}

struct PersonalList: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let page: PersonalPage
    let present: (PersonalAction) -> Void
    var offsets: ProxyScrollOffsets?
    @ViewState private var batchTarget = ChainTarget(choice: .individual)
    @ViewState private var compactServers = false
    @ViewState private var query = ""
    @ViewState private var transport: String?
    @Environment(\.waylineNotify) private var notify
    private var personal: PersonalModel { model.personal }
    private var paths: Bool { page == .chains }

    private var overrideAddress: String? {
        guard paths, batchTarget.choice != .individual else { return nil }
        return batchTarget.address ?? model.settings.settings.kernel.speedTest.effectiveURL
    }

    var body: some View {
        let all = paths ? personal.catalog?.chains ?? [] : personal.catalog?.servers ?? []
        let rows = all.filter { node in
            (transport == nil || transport == node.transport) &&
            (query.isEmpty || node.name.localizedCaseInsensitiveContains(query) ||
             node.source.localizedCaseInsensitiveContains(query) || address(node).localizedCaseInsensitiveContains(query) ||
             pathNames(node).localizedCaseInsensitiveContains(query))
        }
        VStack(alignment: .leading, spacing: theme.metrics.large) {
            PersonalListHeader(page: page, count: all.count, present: present)
            HStack(spacing: 10) {
                WaylineSearchField(title: paths ? String(localized: "搜索代理链或节点", table: "Proxies") : String(localized: "搜索服务器", table: "Proxies"), query: $query).frame(maxWidth: paths ? 300 : .infinity)
                if paths {
                    Spacer(minLength: 0)
                    WaylinePicker(title: String(localized: "统一测速目标", table: "Proxies"), selection: $batchTarget.choice, choices: ChainTarget.choices(batch: true),
                                  style: .compact, fillsWidth: false)
                        .fixedSize().disabled(model.nodes.measuring || model.nodes.diagnosing != nil)
                        .help(String(localized: "临时统一测速目标，不修改已保存的代理链。", table: "Proxies"))
                } else {
                    let protocols = Set(all.map(\.transport)).sorted()
                    WaylinePicker(title: String(localized: "协议"), selection: $transport,
                                  choices: [(nil, String(localized: "全部协议"))] + protocols.map { (Optional($0), $0) },
                                  fillsWidth: false, placeholder: transport ?? String(localized: "全部协议"))
                }
                Button {
                    if model.nodes.measuring { model.nodes.cancelBatch() }
                    else { measure(rows) }
                } label: {
                    Label(model.nodes.measuring ? String(localized: "取消检测") : paths ? String(localized: "链路测速", table: "Proxies") : rows.count == all.count ? String(localized: "全部检测") : String(localized: "检测筛选结果", table: "Proxies"),
                          systemImage: model.nodes.measuring ? "stop.circle" : "speedometer")
                }
                    .buttonStyle(.waylineSecondary).controlSize(.large).fixedSize().disabled((rows.isEmpty || !batchTarget.valid) && !model.nodes.measuring)
                    .help(model.nodes.measuring ? String(localized: "取消当前批次", table: "Proxies") : paths ? String(localized: "通过代理链访问测速地址", table: "Proxies") : String(localized: "按各服务器的检测方式检查当前列表", table: "Proxies"))
            }
            if paths && batchTarget.choice == .custom {
                ChainTargetField(target: $batchTarget).disabled(model.nodes.measuring || model.nodes.diagnosing != nil)
            }
            if rows.isEmpty {
                WaylineEmptyState(title: all.isEmpty ? String(localized: "暂无\(page.localizedTitle)") : String(localized: "没有匹配的\(page.localizedTitle)", table: "Proxies"),
                                  symbol: all.isEmpty ? (paths ? "point.3.connected.trianglepath.dotted" : "server.rack") : "magnifyingglass",
                                  reset: all.isEmpty ? nil : .init { query = ""; transport = nil })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if paths {
                WaylineScrollView(parentInset: theme.metrics.large) {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { node in
                            pathCard(node)
                                .waylineListRow(.detailed, separator: node.id != rows.last?.id)
                        }
                    }.waylineListContainer()
                }.modifier(ProxyScrollMemory(offsets: offsets, key: page.rawValue))
            } else {
                VStack(spacing: 0) {
                    if !model.nodes.measuring {
                        MemberMeasurements(nodes: model.nodes, members: rows.map(ProxyMember.node),
                                           speed: model.settings.settings.kernel.speedTest, measure: measure)
                    }
                    serverTable(rows)
                }
            }
        }.padding(theme.metrics.large)
        .onChange(of: personal.value.revision) {
            query = ""
            transport = nil
        }
    }

    private func index(_ node: ProxyNode) -> Int? { personal.catalog?.servers.firstIndex { $0.id == node.id } }
    private func chain(_ node: ProxyNode) -> PersonalLibrary.Chain? {
        personal.value.chains.first { PersonalLibrary.key($0.id) == node.id }
    }
    private func address(_ node: ProxyNode) -> String {
        if personal.catalog?.unresolved.contains(node.id) == true { return String(localized: "引用失效") }
        return personal.servers[node.id]?.endpoint?.display ?? node.source
    }
    private func pathNames(_ node: ProxyNode) -> String {
        guard let chain = chain(node) else { return "" }
        return chain.hops.compactMap { personal.catalog?.endpoint($0)?.name }.joined(separator: " ")
    }
    private func serverTable(_ rows: [ProxyNode]) -> some View {
        VStack(spacing: 0) {
            WaylineTableHeader { columns(nil) }
            WaylineScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { node in
                        columns(node)
                            .frame(height: theme.metrics.list.server)
                            .waylineListRow(.detailed, separator: node.id != rows.last?.id)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { edit(node) }
                            .contextMenu { actions(node) }
                    }
                }
            }.modifier(ProxyScrollMemory(offsets: offsets, key: page.rawValue))
            .frame(maxHeight: CGFloat(rows.count) * theme.metrics.list.server)
        }
        .waylineListContainer()
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: Bool.self) { $0.size.width < 620 } action: { compactServers = $0 }
    }

    private func columns(_ node: ProxyNode?) -> some View {
        HStack(spacing: compactServers ? 6 : 8) {
            Group {
                if let node {
                    HStack(spacing: compactServers ? 8 : theme.metrics.medium) {
                        ServerRegionIcon(region: personal.region(node), size: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(verbatim: MemberIdentity.displayName(node.name)).font(theme.fonts.label)
                                    .truncationMode(.middle).help(node.name)
                                if personal.servers[node.id]?.original != nil {
                                    Image(systemName: "link").font(theme.fonts.caption).foregroundStyle(theme.colors.indigo)
                                        .help(String(localized: "引用自 ", table: "Proxies") + node.source)
                                }
                            }
                            Text(verbatim: address(node)).font(theme.fonts.compactBody)
                                .foregroundStyle(theme.colors.muted).truncationMode(.middle).help(address(node))
                        }
                    }
                } else { Text("服务器") }
            }.waylineColumn(.init())
            Group {
                if let node {
                    Text(node.transport).font(theme.fonts.compactBody).minimumScaleFactor(0.85).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(theme.materials.control, in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
                } else { Text("协议") }
            }.waylineColumn(.init(compactServers ? 84 : 108))
            Group {
                if let node { connection(node) } else { Text("代理连接", tableName: "Proxies") }
            }.waylineColumn(.init(compactServers ? 98 : 118))
            Group {
                if let node { target(node) } else { Text("目标测速", tableName: "Proxies") }
            }.waylineNumberColumn(compactServers ? 76 : 88)
            Group {
                if let node { more(node) } else { Color.clear.frame(height: 1) }
            }.frame(width: theme.metrics.button(.small, fonts: theme.fonts).height)
        }
        .lineLimit(1).font(node == nil ? theme.fonts.compactBody.weight(.medium) : theme.fonts.body)
        .foregroundStyle(node == nil ? theme.colors.muted : theme.colors.ink)
        .padding(.horizontal, compactServers ? theme.metrics.medium : theme.metrics.large)
    }

    @ViewBuilder private func connection(_ node: ProxyNode) -> some View {
        let nodes = model.nodes
        if personal.unresolved(node) {
            WaylineStatusBadge(.init(String(localized: "未执行"), .neutral), style: .text)
        } else if nodes.active.contains(node.id) {
            WaylineStatusBadge(.init(String(localized: "检测中"), .progress), style: .text)
        } else if nodes.pending.contains(node.id) {
            WaylineStatusBadge(.init(String(localized: "等待中"), .neutral), style: .text)
        } else if let state = nodes.connections[node.id] {
            if state.positive {
                let negotiated = state == .reachable && nodes.skipped.contains(node.id)
                let title = negotiated ? String(localized: "已协商", table: "Proxies") : state.localizedTitle
                WaylineStatusBadge(.init(title, .success), style: .inline, marker: .symbol)
                    .help(connectionHelp(state, negotiated: negotiated))
            } else if state == .unsupported {
                WaylineStatusBadge(.init(state.localizedTitle, .neutral), style: .text).help(String(localized: "此传输无法独立验证连接，可通过目标测速验证", table: "Proxies"))
            } else if state == .unconfirmed {
                WaylineStatusBadge(.init(state.localizedTitle, .neutral), style: .text)
                    .help(String(localized: "本次测速无法确认是否已连接代理。", table: "Proxies"))
            } else {
                WaylineStatusBadge(.init(state.localizedTitle, state == .notRun ? .neutral : .error), style: .text)
            }
        } else { WaylineStatusBadge(.init(String(localized: "未检测"), .neutral), style: .text) }
    }

    private func connectionHelp(_ state: ServerProbe.State, negotiated: Bool) -> String {
        if negotiated { return String(localized: "已协商 SOCKS5 认证方式，未验证账号。", table: "Proxies") }
        if state == .port { return String(localized: "已连接 TCP 端口，尚未验证代理协议及认证", table: "Proxies") }
        if state == .quic { return String(localized: "已完成 QUIC 握手，未验证账号。", table: "Proxies") }
        return String(localized: "已通过代理收到 HTTP 响应，服务是否可用需另行检测。", table: "Proxies")
    }

    @ViewBuilder private func target(_ node: ProxyNode) -> some View {
        let nodes = model.nodes
        if personal.unresolved(node) {
            WaylineStatusBadge(.init(String(localized: "引用失效"), .warning), style: .text)
        } else if personal.servers[node.id]?.preferences.mode == .connection {
            WaylineStatusBadge(.init(String(localized: "已关闭"), .neutral), style: .text)
        } else if !nodes.pending.contains(node.id), nodes.connections[node.id] == .notRun {
            WaylineStatusBadge(.init(String(localized: "未执行"), .neutral), style: .text)
                .help(String(localized: "测速配置或出口不可用，未发起请求。", table: "Proxies"))
        } else {
            MemberDelay(node: node, nodes: nodes, speed: model.settings.settings.kernel.speedTest,
                        untested: String(localized: "未测速"), compact: compactServers)
                .help(personal.servers[node.id]?.preferences.mode == .custom ? String(localized: "自定义测速地址") : String(localized: "全局测速地址", table: "Proxies"))
        }
    }

    @ViewBuilder private func pathCard(_ node: ProxyNode) -> some View {
        if let chain = chain(node), let relay = personal.catalog?.endpoint(chain.relay), let exit = personal.catalog?.endpoint(chain.exit) {
            let speed = model.settings.settings.kernel.speedTest
            let address = overrideAddress ?? chain.testAddress ?? speed.effectiveURL
            let nodes = model.nodes
            let sample = nodes.chainResults[node.id]
            let invalid = personal.catalog?.unresolved.contains(node.id) == true
            let stale = sample != nil && sample?.address != address && !nodes.pending.contains(node.id)
            let running = nodes.diagnosing == node.id
            let diagnostic = invalid || running ? nil : nodes.diagnostics[node.id].flatMap { $0.address == address ? $0 : nil }
            VStack(spacing: theme.metrics.medium) {
                HStack(spacing: theme.metrics.small) {
                    MemberLabel(chain.name, region: personal.memberRegion(node), size: 21)
                        .font(theme.fonts.cardTitle).help(chain.name)
                    Spacer(minLength: 0)
                    Text("链路延迟", tableName: "Proxies").font(theme.fonts.body).foregroundStyle(theme.colors.muted)
                    Group {
                        if invalid { WaylineStatusBadge(.init(String(localized: "引用失效"), .warning), style: .text) }
                        else if stale { WaylineStatusBadge(.init(String(localized: "未测速"), .neutral), style: .text) }
                        else { MemberDelay(node: node, nodes: nodes, speed: speed, untested: String(localized: "未测速")) }
                    }
                        .help(String(localized: "由 Mihomo 测量整条代理链的延迟。开启统一延迟时，优先显示第二次请求的耗时。", table: "Proxies"))
                    more(node)
                }
                ChainDiagram(personal: personal, chain: chain, relay: relay, exit: exit, target: ChainTarget.display(address),
                             result: diagnostic?.result, speed: speed)
                HStack(spacing: theme.metrics.medium) {
                    Spacer(minLength: 0)
                    if let diagnostic {
                        Group {
                            if let result = diagnostic.result {
                                if let ms = result.responseMS {
                                    Text("首次响应 \(ms) ms", tableName: "Proxies")
                                } else {
                                    Text(result.timedOut ? String(localized: "超时") : String(localized: "失败"))
                                }
                            } else {
                                Text("未执行")
                            }
                        }.font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    }
                    Button {
                        if running { nodes.cancelDiagnostic() }
                        else { Task { await nodes.diagnose(node, address: address) } }
                    } label: {
                        Label(running ? String(localized: "取消诊断", table: "Proxies") : String(localized: "分跳诊断", table: "Proxies"),
                              systemImage: running ? "stop.circle" : "stethoscope")
                    }
                    .buttonStyle(.waylineSecondary).controlSize(.small)
                    .disabled(!running && (invalid || !batchTarget.valid || nodes.diagnosing != nil))
                    .help(String(localized: "单独发送 HEAD 请求，记录中转和出口建连耗时。诊断结果不影响链路延迟。", table: "Proxies"))
                }
            }
            .padding(.horizontal, theme.metrics.large).padding(.vertical, theme.metrics.cardVertical)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { edit(node) }.contextMenu { actions(node) }
        }
    }

    private func edit(_ node: ProxyNode) {
        if let chain = chain(node) { present(.chain(chain)) }
        else if let i = index(node), personal.value.servers.indices.contains(i) { present(.edit(.nodes, i)) }
        else if let link = personal.value.links.first(where: { PersonalLibrary.key($0.id) == node.id }) { present(.link(link)) }
    }
    private func more(_ node: ProxyNode) -> some View {
        WaylineRowActions(name: node.name) { actions(node) }
    }
    @ViewBuilder private func actions(_ node: ProxyNode) -> some View {
        if let chain = chain(node) {
            Button(String(localized: "编辑代理链…", table: "Proxies")) { edit(node) }
            Button(String(localized: "删除代理链…", table: "Proxies"), role: .destructive) { present(.remove(chain.id, node.name)) }
        } else if let i = index(node) {
            if personal.value.servers.indices.contains(i) {
                Button(String(localized: "编辑服务器…", table: "Proxies")) { edit(node) }
                Button(String(localized: "复制服务器…", table: "Proxies")) { present(.edit(.nodes, i, copy: true)) }
            }
            if let link = personal.value.links.first(where: { PersonalLibrary.key($0.id) == node.id }) {
                Button(String(localized: "编辑或更换引用…", table: "Proxies")) { present(.link(link)) }
            }
            let id = personal.value.endpoints[i]
            Button("删除…", role: .destructive) { present(.remove(id, node.name)) }
        }
        Divider()
        let profile = model.profile
        Button("设为全局出口") { model.chooseExit(node.id, for: profile, from: profile) }
            .disabled(personal.catalog?.unresolved.contains(node.id) != false)
        Button(paths ? String(localized: "单独测速") : String(localized: "单独检测", table: "Proxies")) { measure([node]) }.disabled(model.nodes.measuring || !batchTarget.valid)
    }
    private func measure(_ nodes: [ProxyNode]) {
        guard !model.nodes.measuring else { return }
        let nodes = nodes.filter { personal.catalog?.unresolved.contains($0.id) == false }
        guard !nodes.isEmpty else { notify(String(localized: "引用失效，请先检查来源。", table: "Proxies"), .error); return }
        let address = overrideAddress
        Task {
            do {
                _ = try await model.nodes.measure(nodes, concurrency: model.settings.settings.kernel.speedTest.concurrency,
                                                  chainOverride: address)
            } catch is CancellationError {} catch { notify(String(localized: "无法完成测速，请检查代理配置后重试。", table: "Proxies"), .error) }
        }
    }
}
