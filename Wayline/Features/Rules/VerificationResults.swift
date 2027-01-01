import SwiftUI
import WaylineApplication
import WaylineDomain

private extension RuleVerification.Result {
    var status: WaylineStatus {
        switch self {
        case .observing: .init(String(localized: "正在观察新连接", table: "Rules"), .progress)
        case .confirmed: .init(String(localized: "符合预期", table: "Rules"), .success)
        case .partial: .init(String(localized: "部分符合预期", table: "Rules"), .warning)
        case .mismatch: .init(String(localized: "未符合预期", table: "Rules"), .warning)
        case .unknown: .init(String(localized: "无法确认", table: "Rules"), .neutral)
        case .empty: .init(String(localized: "未观察到连接", table: "Rules"), .neutral)
        case .interrupted: .init(String(localized: "验证中断", table: "Rules"), .warning)
        }
    }
}

private extension RuleVerification.Finding {
    var explanation: String {
        switch self {
        case .confirmed: String(localized: "命中规则，出口一致。", table: "Rules")
        case .otherRule: String(localized: "命中了其他规则。请核对匹配条件和优先级，出口相同也无法证明目标规则生效。", table: "Rules")
        case .protection: String(localized: "命中 UDP 保护，未使用指定出口。请检查出口的 UDP 支持。", table: "Rules")
        case .otherOutlet: String(localized: "出口与配置不一致，请检查出口设置。", table: "Rules")
        case .uncertainRule: String(localized: "无法唯一确认命中规则，不能仅凭出口判断。", table: "Rules")
        case .uncertainOutlet: String(localized: "已命中目标规则，但缺少可靠的出口信息。", table: "Rules")
        case .uncertainScope: String(localized: "缺少匹配时的进程或地址证据，无法确认是否属于本次范围。", table: "Rules")
        }
    }
}

struct VerificationResults: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let run: VerificationRun
    @Binding var details: Bool
    @Binding var member: UUID?
    @Binding var compared: VerificationComparison?
    let adjustScope: () -> Void
    let open: (VerificationCheck.Action) -> Void
    @ViewState private var old = false
    @ViewState private var limit = 20
    private var evidence: RuleVerification { run.evidence }
    private var observing: Bool { evidence.result == .observing }
    private var counts: RuleVerification.Counts { evidence.counts }
    private var rule: PersonalRule { run.check.rule }
    private var outlet: RuleOutlet { run.check.outlet }

    private var outletDetail: String { evidence.target.hasPrefix("group:") ? "" : outlet.detail }
    private var retained: [RuleVerification.Record] {
        var items = evidence.records
        guard counts.total > items.count else { return items }
        let ids = Set(items.map(\.id))
        for record in evidence.memberExamples.values where !ids.contains(record.id) { items.append(record) }
        if let example = evidence.example, example.member == nil, !ids.contains(example.id) { items.append(example) }
        return items
    }

    var body: some View {
        headline
        if evidence.result == .interrupted {
            DialogSection(title: String(localized: "配置变化", table: "Rules")) {
                VerificationField(String(localized: "验证开始时", table: "Rules"), "clock", run.check.profile, evidence.start.formatted())
                DialogDivider()
                VerificationField(String(localized: "当前配置", table: "Rules"), model.profileGlyph(model.profile), model.label(model.profile))
            }
        }
        if evidence.result == .empty {
            DialogSection {
                Label(String(localized: "短连接可能未被采样。请核对验证范围，并在原应用重新连接，避免复用旧连接。", table: "Rules"), systemImage: "arrow.clockwise")
                DialogDivider()
                Text("确认应用流量进入 Wayline。未观察到连接不能说明走了直连。", tableName: "Rules")
                Button(String(localized: "检查代理设置", table: "Rules")) { open(.settings) }.buttonStyle(.link)
            }
        }
        if evidence.hitSignal {
            WaylineNotice(String(localized: "内核规则计数增加，可能包含内部请求或短连接，无法归属到本次操作。", table: "Rules"), kind: .info)
        }
        if evidence.incomplete {
            WaylineNotice(counts.total == 0 && evidence.result == .unknown
                ? String(localized: "未取得可用的连接快照，请重新验证。", table: "Rules")
                : String(localized: "部分采样不可用，仅显示已记录的连接。", table: "Rules"))
        }
        if (rule.isGroup || observing || counts.total == 0) && evidence.result != .interrupted {
            DialogSection {
                if !rule.isGroup || evidence.scope != .init() || evidence.result == .empty {
                    VerificationField(String(localized: "验证范围", table: "Rules"), "scope", scopeLabel)
                    if evidence.result == .empty {
                        Button(String(localized: "调整范围", table: "Rules"), action: adjustScope).buttonStyle(.link)
                    }
                    DialogDivider()
                }
                VerificationField(String(localized: "预期出口", table: "Rules"), outlet.glyph, outlet.displayTitle, outletDetail)
                if !rule.isGroup && evidence.target.hasPrefix("group:") && run.current(model) {
                    Button(String(localized: "查看策略组", table: "Rules")) { open(.proxy(String(evidence.target.dropFirst(6)))) }.buttonStyle(.link)
                }
            }
        }
        if evidence.result != .interrupted {
            if rule.isGroup { groupTable }
            else if observing { liveTable }
            if !observing && counts.total > 0 && (!rule.isGroup || counts.confirmed < counts.total) { comparison }
        }
        if counts.total > 0 && !observing {
            DisclosureGroup(isExpanded: $details) {
                connectionList
            } label: {
                HStack {
                    Text(String(localized: "连接明细", table: "Rules")).font(theme.fonts.section)
                    Text((member.flatMap { evidence.memberCounts[$0]?.total } ?? counts.total).formatted()).monospacedDigit()
                    if evidence.result == .interrupted { Text(String(localized: "只供参考", table: "Rules")).foregroundStyle(theme.colors.muted) }
                    if let member, let row = run.rules.rule(id: member) {
                        Text(row.name).lineLimit(1)
                        Button(String(localized: "全部", table: "Rules")) { self.member = nil }.buttonStyle(.link)
                    }
                }
            }
        }
        if evidence.previousTraffic && counts.total == 0 {
            WaylineNotice(String(localized: "已有连接仍在传输数据，原应用可能复用了旧路径。", table: "Rules"), kind: .info)
        }
        if !evidence.previous.isEmpty {
            DisclosureGroup(isExpanded: $old) {
                DialogSection {
                    let available = availableIDs
                    if evidence.previousCount > evidence.previous.count {
                        Text(String(localized: "明细仅保留前 50 条。", table: "Rules"))
                    }
                    ForEach(evidence.previous) { row in connection(row, available: available.contains(row.id)) }
                }
            } label: {
                HStack {
                    Text(String(localized: "已有连接", table: "Rules"))
                    Text(evidence.previousCount.formatted()).monospacedDigit()
                    Spacer()
                    Text(String(localized: "未计入本次验证", table: "Rules"))
                }.foregroundStyle(theme.colors.muted)
            }
        }
    }

    private var scopeLabel: String {
        let scope = evidence.scope
        let application = scope.application.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        let match = RuleMatchSummary(rule)
        let hosts = scope.host.isEmpty ? (rule.isGroup ? "" : match.targets(model.personal.value.services)) : scope.host
        let ports = scope.port.map(String.init) ?? rule.ports
        let transport = scope.transport == .any ? rule.transport : scope.transport
        let network = [transport == .any ? "" : transport.localizedTitle, ports].filter { !$0.isEmpty }.joined(separator: " ")
        let pieces = [application ?? (rule.isGroup ? "" : match.applications), hosts, network].filter { !$0.isEmpty }
        return pieces.isEmpty ? rule.name : pieces.joined(separator: " · ")
    }

    private var preceding: VerificationComparison? {
        guard evidence.result == .mismatch, let example = evidence.example else { return nil }
        return run.comparison(for: example)
    }

    private var headline: some View {
        let status = evidence.result.status
        let tone = status.tone.color(theme.colors)
        let unknownExit = run.uniformlyUnknownExit
        let title = unknownExit ? String(localized: "已命中目标规则，出口无法确认", table: "Rules")
            : rule.isGroup && evidence.result == .confirmed ? String(localized: "已观察的连接均符合预期", table: "Rules") : status.title
        return HStack(spacing: theme.metrics.medium) {
            if observing { ProgressView().controlSize(.small) }
            else {
                Image(systemName: evidence.result == .unknown ? "questionmark.circle" : status.tone.symbol)
                    .font(theme.fonts.cardTitle).foregroundStyle(tone)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(theme.fonts.section)
                if observing {
                    Text(String(localized: "请回到原应用重试，切换应用后仍会继续观察。", table: "Rules"))
                } else if evidence.result == .interrupted {
                    Text(String(localized: "运行配置或内核状态已变化。保留中断前的记录，不再合并新连接。", table: "Rules"))
                } else if evidence.result == .empty {
                    Text(String(localized: "没有捕获到相关新连接。快照可能漏掉短连接或被拒绝的请求。", table: "Rules"))
                }
                if unknownExit {
                    if counts.total == 1 {
                        Text("1 条新连接命中目标规则，但缺少可靠的出口信息。", tableName: "Rules")
                    } else {
                        Text("\(counts.total) 条新连接均已命中目标规则，但缺少可靠的出口信息。", tableName: "Rules")
                    }
                } else if let preceding, let observed = preceding.observed, observed == counts.total {
                    if observed == 1 {
                        Text("1 条新连接命中前序规则「\(preceding.earlier.name)」。", tableName: "Rules")
                    } else {
                        Text("\(observed) 条新连接命中前序规则「\(preceding.earlier.name)」。", tableName: "Rules")
                    }
                } else if counts.total > 0, evidence.result != .interrupted {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: theme.metrics.medium) { totals }
                        VStack(alignment: .leading) { totals }
                    }
                }
            }.font(theme.fonts.compactBody)
            Spacer(minLength: 0)
            if observing {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let seconds = max(0, Int(ContinuousClock.now.duration(to: run.deadline).components.seconds) + 1)
                    Text(String(format: "%02d:%02d", seconds / 60, seconds % 60)).monospacedDigit().foregroundStyle(tone)
                }
            }
        }
        .padding(theme.metrics.medium)
        .background(tone.opacity(0.09), in: RoundedRectangle(cornerRadius: theme.metrics.groupRadius))
    }

    @ViewBuilder private var totals: some View {
        Text(String(localized: "新连接", table: "Rules") + " \(counts.total)")
        Text(String(localized: "符合", table: "Rules") + " \(counts.confirmed)").foregroundStyle(theme.colors.success)
        Text(String(localized: "未符合", table: "Rules") + " \(counts.mismatch)").foregroundStyle(theme.colors.warning)
        Text(String(localized: "无法确认", table: "Rules") + " \(counts.unknown)").foregroundStyle(theme.colors.muted)
    }

    private func exitName(_ row: Connection, uncertain: Bool = false) -> String {
        if uncertain { return String(localized: "无法确认", table: "Rules") }
        let target = evidence.expectedTarget(for: row.ruleID)
        return switch row.exit.result {
        case .direct: String(localized: "直连")
        case .reject: String(localized: "拒绝连接", table: "Rules")
        case .unknown:
            if row.outletIDs.contains(target), target.hasPrefix("group:") {
                outlet.displayTitle + " · " + String(localized: "最终节点未知", table: "Rules")
            } else { String(localized: "未知") }
        case .proxy:
            if let group = row.exit.group { group + " · " + row.exit.name }
            else if let source = run.nodeSource(for: row) { row.exit.name + " · " + source }
            else { row.exit.name }
        }
    }

    private func exitGlyph(_ records: [RuleVerification.Record]) -> RoutingGlyph {
        let kinds = Set(records.map(\.row.exit.result))
        guard kinds.count == 1, let kind = kinds.first else { return .system("arrow.triangle.branch") }
        switch kind {
        case .direct: return .direct
        case .reject: return .reject
        case .unknown: return .system("questionmark.circle")
        case .proxy: return .proxy
        }
    }

    private func exitSummary(_ rows: [RuleVerification.Record]) -> String {
        let names = Set(rows.map { exitName($0.row, uncertain: $0.finding == .uncertainOutlet) }).sorted()
        return names.isEmpty ? "—" : names.joined(separator: ", ")
    }

    private var liveTable: some View {
        let grouped = evidence.hostCounts
        return DialogSection(title: String(localized: "相关新连接", table: "Rules")) {
            if grouped.isEmpty { Text(String(localized: "正在等待新连接…", table: "Rules")).foregroundStyle(theme.colors.muted) }
            ForEach(grouped.keys.sorted().prefix(8), id: \.self) { host in
                let total = grouped[host]
                HStack {
                    Label(host, systemImage: "globe").lineLimit(1)
                    Spacer()
                    Text((total?.total ?? 0).formatted())
                    WaylineStatusBadge((total?.result ?? .empty).status, style: .inline, marker: .symbol)
                }
            }
        }
    }

    private var groupTable: some View {
        let grouped = Dictionary(grouping: retained, by: \.member)
        let members = rule.members
        let observed = evidence.memberCounts.count
        let enabled = members.filter(\.enabled).count
        return DialogSection(title: String(localized: "成员规则", table: "Rules")) {
            HStack {
                Text(String(localized: "已观察成员", table: "Rules"))
                Text("\(observed)/\(enabled)").monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                Text(String(localized: "新连接", table: "Rules")).frame(width: 60)
                Text(String(localized: "实际出口", table: "Rules")).frame(width: 130)
                Text(String(localized: "验证结果", table: "Rules")).frame(width: 188, alignment: .leading)
            }.font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            DialogDivider()
            ForEach(members) { row in
                let count = evidence.memberCounts[row.id]
                let records = grouped[row.id] ?? []
                let name = exitSummary(records)
                let status: WaylineStatus = row.enabled
                    ? count?.result.status ?? .init(String(localized: "未观察", table: "Rules"), .neutral)
                    : .init(String(localized: "已停用"), .neutral)
                let line = HStack {
                    Text(row.name).frame(maxWidth: .infinity, alignment: .leading)
                    Text(row.enabled ? (count?.total ?? 0).formatted() : "—").monospacedDigit().frame(width: 60)
                    HStack(spacing: 5) {
                        if !records.isEmpty { exitGlyph(records).icon(18) }
                        Text(name)
                    }.frame(width: 130).help(name)
                    HStack {
                        WaylineStatusBadge(status, style: .inline, marker: .symbol)
                        Spacer(minLength: 0)
                        if !records.isEmpty && !observing { Image(systemName: "chevron.right").foregroundStyle(theme.colors.muted) }
                    }.frame(width: 188)
                }.lineLimit(1).contentShape(Rectangle())
                if !records.isEmpty && !observing {
                    Button { member = row.id; details = true } label: { line }.buttonStyle(.plain)
                } else {
                    line.foregroundStyle(row.enabled ? theme.colors.ink : theme.colors.muted)
                }
                if row.id != members.last?.id { DialogDivider() }
            }
            if counts.total > evidence.memberCounts.values.reduce(0, { $0 + $1.total }) { Text(String(localized: "无法唯一归属成员的连接只计入总数。", table: "Rules")) }
        }
    }

    private func ruleName(_ row: Connection) -> String {
        row.origin == .unknown || !row.candidates.isEmpty ? String(localized: "未知") : row.ruleTitle
    }

    private func priority(_ id: UUID?) -> String {
        guard let id, let index = run.rules.topLevelIndex(of: id) else { return "" }
        if run.rules[index].supportsQuickBlock { return String(localized: "最高优先级", table: "Rules") }
        let label = String(localized: "优先级 \(index)", table: "Rules")
        if let child = run.rules[index].members.firstIndex(where: { $0.id == id }) {
            return label + " · " + String(localized: "组内第 \(child + 1) 条", table: "Rules")
        }
        return label
    }

    @ViewBuilder private var comparison: some View {
        if let example = member.flatMap({ evidence.memberExamples[$0] }) ?? evidence.example {
            let matched = example.finding == .confirmed
            let expected = example.member.flatMap { run.rules.rule(id: $0) } ?? rule
            let sameFinding = counts.total == evidence.records.count && evidence.records.allSatisfy {
                $0.finding == example.finding && $0.row.ruleID == example.row.ruleID && $0.member == example.member
                    && $0.row.candidateRuleIDs == example.row.candidateRuleIDs && $0.row.candidates == example.row.candidates
                    && ruleName($0.row) == ruleName(example.row)
            }
            let all = member == nil && sameFinding
            let shown = all ? retained : [example]
            let pair = run.comparison(for: example)
            let hit = example.row.ruleID == expected.id && example.row.candidates.isEmpty
            let unknown = example.finding == .uncertainOutlet
            HStack {
                Text(all ? String(localized: "分流结果", table: "Rules") : String(localized: "连接示例", table: "Rules"))
                    .font(theme.fonts.section)
                Spacer(minLength: 0)
                Text(scopeLabel).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    .lineLimit(1).truncationMode(.middle).help(scopeLabel)
            }
            DialogSection {
                if !all {
                    VerificationField(String(localized: "目标地址", table: "Rules"), "globe",
                                      example.row.sniffHost ?? example.row.hostName, example.row.transport + " \(example.row.port)")
                    DialogDivider()
                }
                if !matched {
                    VerificationField(String(localized: "预期规则", table: "Rules"), expected.isGroup ? .ruleGroup : .rule, expected.name, priority(expected.id))
                    DialogDivider()
                }
                VerificationField(String(localized: "命中规则", table: "Rules"), hit ? .system("checkmark.circle.fill") : .rule,
                                  ruleName(example.row), priority(example.row.ruleID))
                if example.finding == .uncertainRule, !example.row.candidates.isEmpty {
                    let names = run.rules.resolvedRules.filter { example.row.candidateRuleIDs.contains($0.id) }.map(\.name)
                    let candidates = names.count == example.row.candidates.count ? names : example.row.candidates
                    VerificationField(String(localized: "候选规则", table: "Rules"), "questionmark.circle", candidates.joined(separator: ", "))
                }
                DialogDivider()
                if !rule.isGroup {
                    VerificationField(String(localized: "预期出口", table: "Rules"), outlet.glyph, outlet.displayTitle, outletDetail)
                    DialogDivider()
                }
                VerificationField(String(localized: "实际出口", table: "Rules"), unknown ? .system("questionmark.circle") : exitGlyph(shown),
                                  exitSummary(shown),
                                  warning: example.finding == .otherOutlet || example.finding == .protection ||
                                      (pair != nil && evidence.expectedTarget(for: example.member) != EffectiveConfiguration.Personal.otherTraffic &&
                                       shown.allSatisfy { !$0.row.outletIDs.isEmpty && !$0.row.outletIDs.contains(evidence.expectedTarget(for: $0.member)) }))
                if !run.uniformlyUnknownExit {
                    Text(example.finding.explanation).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
                if run.current(model) {
                    HStack {
                        if let pair, evidence.result != .mismatch {
                            Button(String(localized: "对照规则", table: "Rules")) { compared = pair }
                        }
                        Button(matched ? String(localized: "在规则页查看", table: "Rules") : String(localized: "定位分流规则", table: "Rules")) {
                            open(.locate(expected.id))
                        }
                    }.buttonStyle(.link)
                }
            }
            if let pair, evidence.result == .mismatch, !pair.earlier.supportsQuickBlock, run.current(model) {
                Text("调整顺序并应用后，请重新验证「\(rule.name)」。", tableName: "Rules")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
        }
    }

    private var connectionList: some View {
        let available = availableIDs
        let rows = retained.filter { member == nil || $0.member == member }
        return DialogSection {
            if counts.total > evidence.records.count {
                Text(String(localized: "连接明细仅保留前 500 条和异常示例。", table: "Rules"))
            }
            ForEach(rows.prefix(limit)) { record in
                connection(record.row, available: available.contains(record.id), uncertain: record.finding == .uncertainOutlet)
                if record.finding != .confirmed {
                    Text(record.finding.explanation).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                }
                if record.id != rows.last?.id { DialogDivider() }
            }
            if rows.count > limit { Button(String(localized: "显示更多", table: "Rules")) { limit += 20 }.buttonStyle(.link) }
        }
    }

    private var availableIDs: Set<UUID> {
        Set(model.connections.active.lazy.map(\.id)).union(model.connections.recent.lazy.map(\.id))
    }

    @ViewBuilder private func connection(_ row: Connection, available: Bool, uncertain: Bool = false) -> some View {
        let exit = exitName(row, uncertain: uncertain)
        let target = row.sniffHost.map { $0 + ":\(row.port)" } ?? row.target
        let line = HStack {
            Text(row.started.formatted(date: .omitted, time: .standard)).monospacedDigit()
            VStack(alignment: .leading) {
                Text(target).help(target)
                Text(row.process.label + " · " + row.transport).foregroundStyle(theme.colors.muted)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(ruleName(row)).frame(maxWidth: .infinity, alignment: .leading).help(ruleName(row))
            Text(exit).frame(maxWidth: .infinity, alignment: .trailing).help(exit)
            if available { Image(systemName: "chevron.right") }
        }.lineLimit(1).font(theme.fonts.compactBody).contentShape(Rectangle())
        if available {
            Button { open(.connection(row.id)) } label: { line }.buttonStyle(.plain)
        } else { line }
    }
}
