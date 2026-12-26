import SwiftUI
import WaylineDomain

enum DNSRulePreview: Equatable {
    case protected, hosts(String), rule(Int), policy

    init?(domain: String, settings: DNSSettings, network: DNSNetwork) {
        let name = DNSSettings.clean(domain)
        guard !name.isEmpty else { return nil }
        if settings.isProtected(name, network: network) {
            self = .protected
        } else if let host = settings.hosts.first(where: { $0.active && DNSSettings.clean($0.name) == name }) {
            self = .hosts(host.addresses)
        } else if let index = settings.rules.firstIndex(where: { $0.matches(name) }) {
            self = .rule(index)
        } else {
            self = .policy
        }
    }
}

extension DNSPage {
    var rules: some View {
        let result = previewExpanded ? DNSRulePreview(domain: match, settings: settings, network: model.network) : nil
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: m.cardGap) {
                dnsNotices
                if settings.rules.isEmpty {
                    ruleWelcome
                } else {
                    HStack(spacing: m.small) {
                        WaylineFilterBar {
                            search(String(localized: "搜索规则或域名", table: "DNS"), String(localized: "全部状态"), ["已启用","已停用"])
                        }.frame(maxWidth: 520)
                        Spacer(minLength: 0)
                        add(String(localized: "添加规则"), .rule(newRule("")))
                    }
                    ruleTable(result)
                }
            }
            .padding(m.large)
            .frame(maxHeight: .infinity, alignment: .top)
            if previewExpanded {
                theme.listDivider
                matchPreview(result)
            }
            theme.listDivider
            ruleBar
        }
        .frame(minHeight: 0)
        .onChange(of: settings.rules.isEmpty) { _, empty in
            if empty { query = ""; filter = "" }
        }
    }

    private var ruleWelcome: some View {
        WaylineScrollView {
            VStack(spacing: m.section) {
                DNSRuleArtwork()
                VStack(spacing: m.medium) {
                    Text("为指定域名选择 DNS", tableName: "DNS").font(f.pageTitle)
                    Text("例如，让 example.org 及其子域名使用指定的 DNS 服务器。", tableName: "DNS")
                        .font(f.input).foregroundStyle(c.muted)
                }
                add(String(localized: "添加第一条规则", table: "DNS"), .rule(newRule("")))
                    .controlSize(.large)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.vertical, m.large)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private var orderWidth: CGFloat { compact ? 44 : 64 }

    private func ruleTable(_ result: DNSRulePreview?) -> some View {
        let rows = settings.rules.enumerated().filter { _, r in
            matches(r.name, r.domains) && (filter.isEmpty || r.enabled == (filter == "已启用"))
        }
        let hit = rows.first { result == .rule($0.offset) }?.element.id
        return VStack(spacing: 0) {
            WaylineTableHeader {
                HStack(spacing: gap) {
                    Text("顺序", tableName: "DNS").frame(width: orderWidth)
                    ruleColumns(nil)
                    enableHeader()
                    menuSpace
                }.padding(.horizontal, m.medium)
            }
            if rows.isEmpty {
                emptyTable(hasData: true).frame(maxWidth: .infinity, minHeight: 104)
            } else {
                ScrollViewReader { proxy in
                    WaylineScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows, id: \.element.id) { index, rule in
                                ruleRow(rule, index: index, matched: hit == rule.id, last: rows.last?.offset == index)
                                    .id(rule.id)
                            }
                        }
                        .coordinateSpace(name: "dns-rule-rows")
                    }
                    .onChange(of: ruleDrag?.target) { _, index in
                        if let index, settings.rules.indices.contains(index) {
                            proxy.scrollTo(settings.rules[index].id)
                        }
                    }
                    .onChange(of: hit, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                .frame(maxHeight: CGFloat(rows.count) * m.list.detailed)
            }
            theme.listDivider
            HStack(spacing: m.small) {
                Text("\(rows.count) 条规则 · \(rows.count(where: { $0.element.enabled })) 条已启用", tableName: "DNS")
                    .monospacedDigit().fixedSize()
                Spacer(minLength: 0)
                Text("从上到下匹配，首条命中生效", tableName: "DNS").multilineTextAlignment(.trailing)
            }
            .font(f.compactBody).foregroundStyle(c.muted)
            .padding(.horizontal, m.large).frame(minHeight: m.list.comfortable)
        }
        .waylineListContainer()
    }

    private func ruleColumns(_ rule: DNSRule?) -> some View {
        HStack(spacing: gap) {
            if let r = rule {
                Text(verbatim: r.name).fontWeight(.medium).help(r.name).waylineColumn(.init())
                let domains = r.domains.dnsWords
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(verbatim: domains.first ?? "").truncationMode(.middle)
                        if domains.count > 1 { WaylineCountBadge(domains.count - 1, size: .compact, prefix: "+") }
                    }
                    Text(dnsKinds[r.kind] ?? r.kind).font(f.caption).foregroundStyle(c.muted)
                }.help(r.domains).waylineColumn(.init())
                Group {
                    if let server = settings.server(r.server) {
                        if compact { Text(verbatim: server.name).help(server.name).truncationMode(.middle) }
                        else { serverName(server) }
                    } else { Text(verbatim: "—") }
                }.waylineColumn(.init())
                routeLabel(r.route).waylineColumn(.init())
            } else {
                Text("规则名称", tableName: "DNS").waylineColumn(.init())
                Text("匹配域名", tableName: "DNS").waylineColumn(.init())
                Text("DNS 服务器", tableName: "DNS").waylineColumn(.init())
                Text("查询出口", tableName: "DNS").waylineColumn(.init())
            }
        }.lineLimit(1).contentShape(Rectangle())
    }

    private func ruleHandle(_ rule: DNSRule, index: Int) -> some View {
        VStack(spacing: 2) {
            ForEach(0..<3) { _ in
                HStack(spacing: 2) {
                    Circle().frame(width: 3, height: 3)
                    Circle().frame(width: 3, height: 3)
                }
            }
        }
        .foregroundStyle(ruleDrag?.source == index ? c.accent : c.muted)
        .frame(width: 20, height: m.list.detailed).contentShape(Rectangle())
        .help(String(localized: "拖动排序", table: "Subscriptions"))
        .accessibilityElement().accessibilityLabel(String(localized: "调整顺序，") + rule.name)
        .accessibilityAction(named: String(localized: "上移")) { move(rule.id, -1) }
        .accessibilityAction(named: String(localized: "下移")) { move(rule.id, 1) }
        .gesture(DragGesture(coordinateSpace: .named("dns-rule-rows"))
            .updating($ruleDrag) { value, state, _ in
                let target = Int(floor(value.location.y / m.list.detailed))
                state = settings.rules.indices.contains(target) ? (index, target) : nil
            }
            .onEnded { value in
                let target = Int(floor(value.location.y / m.list.detailed))
                guard settings.rules.indices.contains(target) else { return }
                _ = moveRule(rule.id, to: settings.rules[target].id)
            })
    }

    private func ruleRow(_ rule: DNSRule, index: Int, matched: Bool, last: Bool) -> some View {
        let sortable = !model.readOnly && query.isEmpty && filter.isEmpty && settings.rules.count > 1
        let below = (ruleDrag?.source ?? index) < index
        return HStack(spacing: gap) {
            HStack(spacing: 4) {
                if sortable { ruleHandle(rule, index: index) }
                Text("\(index + 1)").monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }.frame(width: orderWidth).opacity(rule.enabled ? 1 : 0.55)
            Button { panel = .rule(rule) } label: {
                ruleColumns(rule).frame(height: m.list.detailed)
            }.buttonStyle(.waylineRow).opacity(rule.enabled ? 1 : 0.55)
            enabled(rule, name: rule.name, \.rules, \.enabled).frame(width: toggleWidth)
            menu(rule.id, .rule(rule)).frame(width: actionsWidth)
        }
        .padding(.horizontal, m.medium)
        .waylineListRow(.detailed, selected: matched, separator: !last)
        .overlay(alignment: .leading) {
            if matched { c.accent.frame(width: 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(matched ? .isSelected : [])
        .overlay(alignment: below ? .bottom : .top) {
            if ruleDrag?.target == index && ruleDrag?.source != index {
                c.accent.frame(height: 2).allowsHitTesting(false)
            }
        }
    }

    func moveRule(_ id: String, to target: String) -> Bool {
        guard !model.readOnly, id != target,
              let from = settings.rules.firstIndex(where: { $0.id == id }),
              let to = settings.rules.firstIndex(where: { $0.id == target }) else { return false }
        model.change { draft in
            let rule = draft.rules.remove(at: from)
            draft.rules.insert(rule, at: to)
        }
        return settings.rules[to].id == id
    }

    private var ruleBar: some View {
        HStack(spacing: m.medium) {
            Button { panel = .advanced("VPN 与局域网") } label: {
                HStack(spacing: m.small) {
                    Image(systemName: "checkmark.shield").font(f.fieldIcon).foregroundStyle(c.muted)
                    Text("VPN 分域", tableName: "DNS").fontWeight(.medium)
                    Image(systemName: "chevron.right").font(f.caption).foregroundStyle(c.muted)
                    let count = protectedSuffixCount
                    Text(count > 0 ? String(localized: "内网域名保护 · \(count) 个后缀", table: "DNS")
                                   : String(localized: "暂未识别内网后缀", table: "DNS"))
                        .foregroundStyle(c.muted)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Spacer(minLength: 0)
            Button {
                focused = false
                previewExpanded.toggle()
            } label: {
                HStack(spacing: m.small) {
                    Label("匹配预览", systemImage: "point.3.connected.trianglepath.dotted")
                    Image(systemName: previewExpanded ? "chevron.down" : "chevron.up").font(f.caption)
                }.foregroundStyle(c.accent)
            }
            .buttonStyle(.plain).fixedSize()
            .accessibilityValue(previewExpanded ? Text("已展开") : Text("已折叠"))
        }
        .padding(.horizontal, m.cardInset).frame(minHeight: m.rowHeight)
        .background(theme.materials.card.opacity(0.5))
    }

    private func matchPreview(_ result: DNSRulePreview?) -> some View {
        VStack(alignment: .leading, spacing: m.medium) {
            WaylineCardHeader(String(localized: "匹配预览"), symbol: "point.3.connected.trianglepath.dotted") {
                Text("仅本地匹配，不发送 DNS 查询", tableName: "DNS").font(f.compactBody).foregroundStyle(c.muted)
            }
            let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: m.small))
                                 : AnyLayout(HStackLayout(spacing: m.section))
            layout {
                WaylineField(focused: matchFocused) {
                    TextField(String(localized: "输入域名，仅本地匹配", table: "DNS"), text: $match)
                        .focused($matchFocused).accessibilityLabel(String(localized: "测试域名", table: "DNS"))
                        .task { await Task.yield(); matchFocused = true }
                    if !match.isEmpty {
                        Button("清空", systemImage: "xmark") { match = ""; matchFocused = true }
                            .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(c.muted)
                    }
                }.frame(minWidth: 190, maxWidth: compact ? .infinity : 310)
                if let result { matchResult(result).lineLimit(1) }
            }
        }.padding(m.cardInset).background(theme.materials.card)
    }

    @ViewBuilder private func matchResult(_ result: DNSRulePreview) -> some View {
        switch result {
        case .protected:
            Label(String(localized: "内网保护优先，不使用公共 DNS", table: "DNS"), systemImage: "lock")
        case .hosts(let addresses):
            Label("Wayline Hosts  →  " + addresses, systemImage: "globe").help(addresses)
        case .rule(let index):
            let rule = settings.rules[index]
            let server = settings.server(rule.server)
            HStack(spacing: m.medium) {
                Image(systemName: "checkmark.circle").foregroundStyle(c.success)
                Text("命中 #\(index + 1) \(rule.name)", tableName: "DNS").fontWeight(.medium).help(rule.name)
                Image(systemName: "arrow.right").foregroundStyle(c.muted)
                if let server { serverName(server) } else { Text(verbatim: "—") }
                Image(systemName: "arrow.right").foregroundStyle(c.muted)
                routeLabel(rule.route.isEmpty ? server?.route ?? "" : rule.route)
            }
        case .policy:
            Text("未命中分域规则，使用解析策略", tableName: "DNS")
        }
    }
}

private struct DNSRuleArtwork: View {
    @Environment(\.wayline) private var theme

    var body: some View {
        let colors = theme.colors
        Canvas { context, _ in
            let blue = colors.accent.opacity(0.78)
            for side: CGFloat in [-1, 1] {
                let y = 56 + side * 36
                let tint = side < 0 ? blue : colors.mint
                var path = Path()
                path.move(to: CGPoint(x: 74, y: 56))
                path.addLine(to: CGPoint(x: 96, y: 56))
                path.addCurve(to: CGPoint(x: 162, y: y), control1: CGPoint(x: 130, y: 56), control2: CGPoint(x: 104, y: y))
                context.stroke(path, with: .color(tint), lineWidth: 2)
                for point in [CGPoint(x: 96, y: 56), CGPoint(x: 142, y: y)] {
                    let dot = Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
                    context.fill(dot, with: .color(colors.card))
                    context.stroke(dot, with: .color(tint), lineWidth: 2)
                }
                let server = Path(roundedRect: CGRect(x: 158, y: y - 18, width: 60, height: 36), cornerRadius: 9)
                context.fill(server, with: .color(blue.opacity(0.08)))
                context.stroke(server, with: .color(blue.opacity(0.65)), lineWidth: 2)
                for offset: CGFloat in [-6, 6] {
                    let slot = Path(roundedRect: CGRect(x: 165, y: y + offset - 3, width: 32, height: 6), cornerRadius: 3)
                    context.fill(slot, with: .color(blue.opacity(0.32)))
                    let light = Path(ellipseIn: CGRect(x: 205, y: y + offset - 3, width: 6, height: 6))
                    context.fill(light, with: .color(offset < 0 ? colors.mint : colors.muted.opacity(0.45)))
                }
            }
        }
        .frame(width: 220, height: 112)
        .overlay(alignment: .leading) {
            Image(systemName: "globe").resizable().fontWeight(.thin).scaledToFit()
                .foregroundStyle(colors.accent.opacity(0.78))
                .frame(width: 76, height: 76).background(colors.accent.opacity(0.07), in: Circle())
        }
        .accessibilityHidden(true)
    }
}
