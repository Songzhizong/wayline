import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

extension ServiceResult {
    var selectionStatus: String {
        if state == .normal { return accessTitle }
        switch code {
        case 300...399: return selectionText("重定向")
        case 401: return selectionText("需要认证")
        case 403, 451: return selectionText("访问受限")
        case 429: return selectionText("请求过多")
        case 500...599: return selectionText("服务端错误")
        default: return accessTitle
        }
    }
}

extension SelectionRow {
    static func table(_ rows: [Self]) -> String {
        let header = [selectionText("出口"), "HTTP", selectionText("服务响应"), selectionText("结果")]
        let lines = rows.map { row in
            // Keep subscription names in one spreadsheet cell and out of formula evaluation.
            var name = row.choice.name.components(separatedBy: .newlines.union(.init(charactersIn: "\t")))
                .joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if let first = name.first, "=+-@".contains(first) { name = "'" + name }
            let code = row.result.flatMap { $0.code > 0 ? String($0.code) : nil } ?? "—"
            return [name, code, row.response, row.status]
        }
        return ([header] + lines).map { $0.joined(separator: "\t") }.joined(separator: "\n")
    }

    var response: String {
        guard let result, result.code > 0 else { return "—" }
        return "\(result.milliseconds) ms"
    }
    var status: String {
        switch state {
        case .waiting: return selectionText("等待中")
        case .preparing: return selectionText("准备中")
        case .testing: return selectionText("检测中")
        case .cancelled: return selectionText("已取消")
        case .skipped: return selectionText("未执行")
        case .stale: return selectionText("原环境已失效")
        case .completed: break
        }
        guard let result else { return "—" }
        if matches { return selectionText("符合预期") }
        return result.selectionStatus
    }
    var reason: String? {
        if state == .stale { return selectionText("来源、依赖或运行环境已变化，请重新检测。") }
        if let issue { return issue }
        switch report?.issue {
        case .busy: return selectionText("本地检测名额已满，请稍后重试。")
        case .unsupported: return selectionText("动态路径可能改变选路，请选择固定成员")
        case .invalidPath: return selectionText("依赖缺失或无法独立构建")
        case .interrupted: return selectionText("检测中断")
        case nil: return nil
        }
    }
    var actual: String {
        if let last = evidence.last, !last.isEmpty { return last }
        return report?.result?.exit ?? selectionText("未能确认")
    }
}

enum SelectionResultFilter: String, CaseIterable {
    case all = "全部", matched = "符合预期", unmatched = "未匹配", noResult = "无结果"

    func includes(_ row: SelectionRow) -> Bool {
        switch self {
        case .all: true
        case .matched: row.matches
        case .unmatched: row.result != nil && !row.matches
        case .noResult: row.result == nil
        }
    }
}

struct SelectionResults: View {
    @Environment(\.waylineNotify) private var notify
    @Environment(\.wayline) private var theme
    @Bindable var run: SelectionSession
    let narrow: Bool
    let short: Bool
    @FocusState private var listFocused: Bool
    @ViewState private var filter = SelectionResultFilter.all
    @ViewState private var column = 5
    @ViewState private var descending = false

    private var sorted: [SelectionRow] {
        if run.running {
            let current = Set(run.round.map(\.id))
            return run.round + run.fixed.filter { !current.contains($0.id) }
        }
        return run.fixed.sorted { left, right in
            let a = descending ? right : left
            let b = descending ? left : right
            switch column {
            case 0: return a.choice.name.localizedStandardCompare(b.choice.name) == .orderedAscending
            case 1: return a.choice.source < b.choice.source
            case 2: return (run.delay(a.id) ?? .max) < (run.delay(b.id) ?? .max)
            case 3: return (a.result?.code ?? 0 > 0 ? a.result?.milliseconds ?? .max : .max) <
                (b.result?.code ?? 0 > 0 ? b.result?.milliseconds ?? .max : .max)
            case 4: return (a.result?.code ?? 0) < (b.result?.code ?? 0)
            default: return ServiceSelection.rank(a.result) < ServiceSelection.rank(b.result)
            }
        }
    }

    private var summary: String {
        if let best = run.fastest, let ms = best.result?.milliseconds {
            guard let baseline = run.rows.first(where: { $0.id.isEmpty && $0.matches && $0.batch == best.batch })?.result
            else { return "" }
            let delta = baseline.milliseconds - ms
            if delta == 0 { return selectionText("与当前路径耗时相同。") }
            return String(format: selectionText(delta > 0 ? "比当前路径少用 %d ms。" : "比当前路径多用 %d ms。"), abs(delta))
        }
        let groups = Dictionary(grouping: run.fixed) { row in
            [row.status, row.result?.failedPhase?.title].compactMap { $0 }.joined(separator: " · ")
        }
        var text = groups.keys.sorted().map { "\($0) × \(groups[$0]?.count ?? 0)" }.joined(separator: "  ")
        if run.fixed.contains(where: { $0.result?.code == 429 }) { text += " " + selectionText("请稍后重试。") }
        return text
    }

    var body: some View {
        let fixed = run.fixed
        let matches = fixed.filter(\.matches).count
        let round = run.round
        let queued = round.filter { $0.state == .waiting }.count
        let active = round.filter { $0.state == .preparing || $0.state == .testing }.count
        let completed = round.count - active - queued
        let message = run.running ? "" : summary
        let fastest = run.fastest?.id
        VStack(alignment: .leading, spacing: short ? 5 : 10) {
            HStack {
                Text(selectionText(run.running ? "正在检测" : "检测结果")).font(theme.fonts.cardTitle)
                if run.running && !round.isEmpty {
                    Text(verbatim: "\(completed) / \(round.count)")
                    Spacer()
                    Text(String(format: selectionText("%d 个活动 · %d 个等待中"), active, queued))
                } else if !run.running {
                    if !narrow {
                        Text(String(format: selectionText("%d 个候选 · %d 个符合预期"), fixed.count, matches)).foregroundStyle(theme.colors.muted)
                    }
                    Spacer(minLength: 0)
                    Picker(selectionText("筛选候选出口"), selection: $filter) {
                        ForEach(SelectionResultFilter.allCases, id: \.self) { option in
                            Text(selectionText(option.rawValue) + "  " + String(fixed.count(where: option.includes))).tag(option)
                        }
                    }.labelsHidden().fixedSize()
                    Button(selectionText("调整候选"), systemImage: "slider.horizontal.3") {
                        run.showingResults = false
                        run.message = nil
                    }.buttonStyle(.waylineGhost)
                }
            }.lineLimit(1)
            if run.running && !round.isEmpty { ProgressView(value: Double(completed), total: Double(round.count)) }
            if let current = run.rows.first(where: { $0.id.isEmpty }) {
                currentPath(current, difference: run.running || matches == 0 ? "" : message)
            }
            if !run.running && !fixed.isEmpty && matches == 0 {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectionText(fixed.allSatisfy { $0.result == nil } ? "全部未执行或已失效" : "没有出口符合预期")).fontWeight(.semibold)
                        Text(message).font(theme.fonts.compactBody).lineLimit(2).help(message)
                    }
                    Spacer(minLength: 0)
                }.padding(7)
                    .background(theme.colors.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
            let refs = run.rows.filter { $0.choice.reference && !$0.id.isEmpty }
            let displayed = filter == .all ? refs + sorted : sorted.filter(filter.includes)
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    heading(0).frame(maxWidth: .infinity, alignment: .leading)
                    if !narrow {
                        heading(1).frame(width: 122, alignment: .leading)
                        heading(2).frame(width: 88)
                    }
                    heading(3).frame(width: narrow ? 106 : 140)
                    heading(4).frame(width: 48)
                    heading(5).frame(width: narrow ? 115 : 145, alignment: .leading)
                }.padding(.horizontal, 14).frame(height: 30).background(theme.colors.muted.opacity(0.08))
                List(selection: Binding(get: { run.selection.subtracting([""]) }, set: { keys in
                    if keys != run.selection && (!keys.isEmpty || !run.selection.contains("")) {
                        run.suggestedID = nil
                        run.selection = keys
                    }
                })) {
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { index, row in
                        let selected = run.selection.contains(row.id)
                        resultRow(row, fastest: row.id == fastest)
                            .modifier(WaylineRowSelection(
                                stripedRowIndex: index, selected: selected,
                                joinsAbove: selected && index > 0 && run.selection.contains(displayed[index - 1].id),
                                joinsBelow: selected && index + 1 < displayed.count && run.selection.contains(displayed[index + 1].id),
                                focused: listFocused
                            ))
                            .tag(row.id)
                    }
                }
                // Switch between queue order and ranked rows outside the active
                // NSTableView update. Selection stays in the session by resource ID.
                .id(run.running)
                .onChange(of: run.running) { _, running in
                    if running { filter = .all }
                }
                .onChange(of: displayed.map(\.id)) { _, ids in
                    run.selection.formIntersection(ids + [""])
                }
                .overlay {
                    if displayed.isEmpty && filter != .all {
                        Button(selectionText("显示全部候选")) { filter = .all }.buttonStyle(.waylineGhost)
                    }
                }
                .focused($listFocused)
                .contextMenu(forSelectionType: String.self) { ids in
                    copyActions(displayed, selection: ids)
                } primaryAction: { ids in
                    guard ids.count == 1, let row = displayed.first(where: { ids.contains($0.id) }) else { return }
                    run.selection = ids
                    run.detail = row.choice
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .onKeyPress(.return) {
                    guard let choice = run.chosen?.choice else { return .ignored }
                    run.detail = choice
                    return .handled
                }
            }.waylineCardSurface(.dialogList)
            HStack {
                if run.running, run.chosen == nil, let completed = run.rows.first(where: { $0.result != nil }) {
                    Button(selectionText("查看已完成项"), systemImage: "chevron.right") {
                        run.selection = [completed.id]
                        run.detail = completed.choice
                    }.buttonStyle(.waylineGhost)
                }
                if let row = run.chosen {
                    if !run.running, !row.choice.reference, let node = row.choice.member.node, run.valid(row.choice) {
                        let favorite = run.model.nodes.favorites.contains(node.id)
                        Button(selectionText(favorite ? "取消收藏" : "收藏节点"), systemImage: favorite ? "star.fill" : "star") {
                            Task { await run.model.nodes.toggle(node) }
                        }.buttonStyle(.waylineGhost)
                    }
                    Button(selectionText("查看详情"), systemImage: "chevron.right") { run.detail = row.choice }
                        .buttonStyle(.waylineGhost).keyboardShortcut(.return, modifiers: [])
                }
                Spacer()
                Menu(String(localized: "复制"), systemImage: "doc.on.doc") {
                    copyActions(displayed, selection: run.selection)
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineIcon)
                    .help(selectionText("复制检测结果")).disabled(displayed.isEmpty)
                if run.service != nil && run.request.fill == nil && !run.running {
                    Button(selectionText("查看匹配范围"), systemImage: "chevron.right") { run.inspecting = true }
                        .buttonStyle(.waylineGhost)
                }
            }.lineLimit(1)
        }
    }

    @ViewBuilder private func copyActions(_ displayed: [SelectionRow], selection: Set<String>) -> some View {
        let selected = displayed.filter { selection.contains($0.id) }
        Button(selectionText("复制选中结果")) { notify.copy(SelectionRow.table(selected)) }
            .disabled(selected.isEmpty)
        Button(selectionText("复制列表结果")) { notify.copy(SelectionRow.table(displayed)) }
            .disabled(displayed.isEmpty)
        Divider()
        let names = selected.compactMap { $0.choice.member.node?.name }
        Button(selectionText("复制选中节点名称")) { notify.copy(names.joined(separator: "\n")) }
            .disabled(names.isEmpty)
        let allNames = displayed.compactMap { $0.choice.member.node?.name }
        Button(selectionText("复制列表节点名称")) { notify.copy(allNames.joined(separator: "\n")) }
            .disabled(allNames.isEmpty)
    }

    private func currentPath(_ row: SelectionRow, difference: String) -> some View {
        Button {
            run.suggestedID = nil
            run.selection = [row.id]
        } label: {
            HStack {
                Label(row.choice.name, systemImage: "arrow.triangle.branch").fontWeight(.semibold)
                if row.report != nil {
                    Text(row.actual).foregroundStyle(theme.colors.muted).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if !narrow && !difference.isEmpty {
                    Text(difference).foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
                }
                if let result = row.result, result.code > 0 {
                    Text(row.response).fontWeight(.medium)
                    Text(verbatim: "HTTP \(result.code)")
                    if !row.matches { Label(row.status, systemImage: "exclamationmark.circle").foregroundStyle(theme.colors.warning) }
                } else { Text(row.status) }
            }.font(theme.fonts.compactBody).monospacedDigit().lineLimit(1)
                .padding(.horizontal, 12).frame(height: short ? 28 : 38)
                .background(theme.colors.accent.opacity(run.selection.contains(row.id) ? 0.18 : 0)).contentShape(Rectangle())
        }.buttonStyle(.waylineRow).help(row.reason ?? row.actual)
            .simultaneousGesture(TapGesture(count: 2).onEnded { run.detail = row.choice })
    }

    private func heading(_ i: Int) -> some View {
        let labels = ["出口", "来源", "常规延迟", "服务响应", "HTTP", "结果"]
        let label = i == 3 && !narrow ? String(format: selectionText("%@ 响应"), run.target.name) :
            i == 4 ? "HTTP" : selectionText(labels[i])
        return Button(label + (column == i && !run.running ? (descending ? " ↓" : " ↑") : "")) {
            descending = column == i ? !descending : false
            column = i
        }.buttonStyle(.plain).font(theme.fonts.caption.weight(.medium)).lineLimit(1).disabled(run.running)
    }

    private func resultRow(_ row: SelectionRow, fastest: Bool) -> some View {
        let executing = row.state == .testing || row.state == .preparing
        return HStack(spacing: 6) {
            if row.choice.reference {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(theme.colors.accent)
                let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())
                layout {
                    Text(row.choice.name).fontWeight(.medium)
                    if row.report != nil { Text(row.actual).foregroundStyle(.secondary).font(theme.fonts.caption) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ChoiceLabel(item: row.choice, model: run.model, subtitle: narrow).frame(maxWidth: .infinity, alignment: .leading)
                if !narrow {
                    Text(row.choice.source).frame(width: 122, alignment: .leading).truncationMode(.middle)
                    Text(run.delayLabel(row.id)).foregroundStyle(theme.colors.muted).frame(width: 88)
                }
            }
            HStack(spacing: 4) {
                Text(row.response).fontWeight(fastest ? .bold : .medium).layoutPriority(1)
                    .foregroundStyle(fastest ? theme.colors.accent : theme.colors.ink)
                Text(selectionText("最快")).font(theme.fonts.caption)
                    .foregroundStyle(theme.colors.accent)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(theme.colors.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                    .opacity(fastest ? 1 : 0)
                    .accessibilityHidden(!fastest)
            }.frame(width: narrow ? 106 : 140)
            Text(row.result.flatMap { $0.code == 0 ? nil : String($0.code) } ?? "—").frame(width: 48)
            HStack(spacing: 5) {
                if executing { ProgressView().controlSize(.small) }
                else { Image(systemName: row.matches ? "checkmark.circle.fill" : row.result == nil ? "clock" : "exclamationmark.circle") }
                Text(row.status)
                Spacer(minLength: 0)
                if !executing && row.state != .waiting {
                    Button(selectionText("查看详情"), systemImage: "chevron.right") { run.detail = row.choice }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                }
            }.foregroundStyle(row.matches ? theme.colors.success : row.result == nil ? theme.colors.muted : theme.colors.warning)
                .frame(width: narrow ? 115 : 145, alignment: .leading)
        }.lineLimit(1).monospacedDigit().font(theme.fonts.compactBody)
            .frame(minHeight: narrow ? 40 : 32).contentShape(Rectangle())
            .help(row.reason ?? row.status)
    }
}

struct SelectionActions: View {
    @Environment(\.dismiss) private var dismiss
    let run: SelectionSession
    let narrow: Bool

    var body: some View {
        HStack {
            if run.running {
                if run.request.quick, let fill = run.request.fill, let best = run.bestSoFar,
                   let adoption = run.adoption(best.choice) {
                    Text(selectionText("当前最快")).foregroundStyle(.secondary)
                    Text(best.choice.name).lineLimit(1).truncationMode(.middle).help(best.choice.name)
                    Text(best.response).monospacedDigit().fixedSize()
                    Spacer(minLength: 0)
                    Button(selectionText("停止")) { run.stop() }.buttonStyle(.waylineSecondary)
                        .disabled(run.stopping).keyboardShortcut(.cancelAction)
                    Button(selectionText("使用此节点")) {
                        run.stop()
                        fill(adoption)
                        dismiss()
                    }.buttonStyle(.waylinePrimary)
                } else {
                    Text(selectionText("停止后将保留已完成的结果")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(selectionText("停止并保留结果")) { run.stop() }.buttonStyle(.waylinePrimary)
                        .disabled(run.stopping).keyboardShortcut(.cancelAction)
                }
            } else {
                let count = run.nextChoices.count
                let tested = run.fixed.compactMap(\.result)
                let canAppend = count > 0 && !tested.isEmpty && !tested.allSatisfy { $0.code == 429 }
                let showNext = canAppend && run.fastest == nil
                WaylineFilterMenu(title: selectionText("重新检测"), style: .standard) {
                    retry("全部", run.rows)
                    retry("异常", run.rows.filter { $0.result != nil && !$0.matches })
                    retry("选中项", run.rows.filter { run.selection.contains($0.id) })
                    retry("等待中和已取消项", run.rows.filter(\.pending))
                }.fixedSize().disabled(!run.ready)
                if canAppend && !showNext && !narrow { nextButton(count).buttonStyle(.waylineSecondary) }
                Spacer(minLength: 0)
                Button("完成") { dismiss() }.buttonStyle(.waylineSecondary).keyboardShortcut(.cancelAction)
                let item = run.chosen.flatMap { $0.result != nil && run.valid($0.choice) && run.ready ? $0.choice : nil }
                Menu {
                    if narrow && canAppend && !showNext { nextButton(count) }
                    Button(selectionText("添加到服务可用性")) {
                        var draft = run.target
                        draft.id = UUID()
                        run.editingService = draft
                    }
                    if let item {
                        if run.request.fill == nil {
                            if item.exit != nil {
                                Button(selectionText("为服务设置分流…")) { run.applying = item }
                            }
                            if !run.groups(for: item).isEmpty {
                                Button(selectionText("切换策略组节点")) { run.switching = item }
                            }
                        }
                        if let actual = run.actualNode, let adoption = run.adoption(actual) {
                            Button(selectionText("使用本次节点")) {
                                if let fill = run.request.fill { fill(adoption); dismiss() }
                                else { run.applying = actual }
                            }
                        }
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylineIcon).accessibilityLabel("更多操作").help("更多操作")
                if let item, run.chosen?.matches == true || run.request.fill != nil {
                    primary(item)
                } else if showNext {
                    nextButton(count).buttonStyle(.waylinePrimary)
                } else if run.fastest == nil && run.selection.isEmpty && tested.isEmpty {
                    Button(selectionText("更换目标…")) { run.editingTarget = true }.buttonStyle(.waylineSecondary)
                }
            }
        }.controlSize(.large).lineLimit(1)
    }

    private func nextButton(_ count: Int) -> some View {
        Button(String(format: selectionText("再检测 %d 个"), count)) { run.appendNext() }
            .disabled(!run.ready)
    }

    @ViewBuilder private func primary(_ item: SelectionChoice) -> some View {
        if run.canSwitchOrigin(to: item) {
            Button(selectionText("切换此策略组…")) { run.switching = item }.buttonStyle(.waylinePrimary)
        } else if let adoption = run.adoption(item) {
            if let fill = run.request.fill {
                Button(selectionText(run.request.quick && !item.reference && item.member != .direct ? "使用此节点" : "使用此出口")) {
                    fill(adoption)
                    dismiss()
                }.buttonStyle(.waylinePrimary)
            } else if let change = run.simpleChange(item) {
                let title = change.detachFrom != nil ? String(format: selectionText("应用到 %@…"), run.destination) :
                    change.rule.enabled ? String(format: selectionText("应用到 %@"), run.destination) : selectionText("启用并应用")
                Button(title) {
                    run.message = nil
                    if change.detachFrom != nil { run.confirming = change }
                    else { Task { await run.apply(change, to: item) } }
                }.buttonStyle(.waylinePrimary).waylineLoading(run.saving).help(title)
            } else {
                Button(selectionText("为服务设置分流…")) { run.applying = item }.buttonStyle(.waylinePrimary)
            }
        }
    }

    private func retry(_ title: String, _ items: [SelectionRow]) -> some View {
        Button(selectionText(title) + " (\(items.count))") { run.requestRun(items.map(\.id)) }.disabled(items.isEmpty)
    }
}

struct SelectionDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let run: SelectionSession
    let item: SelectionChoice
    let finish: () -> Void
    @ViewState private var expanded = true

    var body: some View {
        let row = run.rows.first { $0.id == item.id }
        let result = row?.report?.result
        FrostDialog(size: .standard, title: selectionText("检测详情"), subtitle: run.target.name + " · " + run.target.address,
                    symbol: "point.topleft.down.to.point.bottomright.curvepath",
                    leadingAction: AnyView(HStack {
                        Button(selectionText("返回检测结果"), systemImage: "arrow.left") { dismiss() }
                            .buttonStyle(.waylineGhost)
                        Spacer()
                        Button("完成") { dismiss(); finish() }.buttonStyle(.waylineSecondary).controlSize(.large)
                    }),
                    enabled: !run.running && run.ready,
                    cancelTitle: nil, cancel: { dismiss() },
                    primary: selectionText("复测此出口"), submit: {
            dismiss()
            run.requestRun([item.id])
        }) {
            if let row {
                let hint = row.reason ?? result?.httpStatus ?? result?.failedPhase?.title ?? selectionText("未能确认")
                WaylineNotice(hint, kind: row.matches ? .success : .warning, title: row.status)
                WaylineInfoRow(selectionText("指定出口")) { ChoiceLabel(item: item, model: run.model, subtitle: true) }
                WaylineInfoRow(selectionText("实际出口"), value: row.actual)
                WaylineInfoRow(selectionText("请求条件"), value: run.target.selectionSummary + " · " +
                    selectionText(run.target.follow ? "跟随重定向" : "不跟随重定向"))
                if let date = row.date { WaylineInfoRow(selectionText("检测时间"), value: date.formatted()) }
                if !item.reference {
                    WaylineInfoRow(selectionText("常规延迟"), value: run.normalDelay(item.id) ?
                        run.model.nodes.delayText(item.id, untested: "—") : selectionText("入口或其他目标，不计入排序"))
                }
                if let result {
                    if result.state == .reachable { Text(result.accessTitle) }
                    if result.code == 429 { Text(selectionText("请稍后重试。")) }
                    if let rule = result.rule { WaylineInfoRow(String(localized: "命中规则"), value: rule) }
                    if result.code == 0 { ServiceFailureDetails(result: result) }
                    else { WaylineInfoRow(selectionText("服务响应"), value: "\(result.milliseconds) ms") }
                    if let hops = row.report?.hops, hops.count > 1 {
                        ForEach(hops.indices, id: \.self) { i in
                            let hop = hops[i]
                            let label = hop.code > 0 ? "HTTP \(hop.code)" : "—"
                            let evidence = row.evidence[i].isEmpty ? selectionText("未能确认") : row.evidence[i]
                            WaylineInfoRow("#\(i + 1) · " + label, value: [evidence, hop.rule].compactMap { $0 }.joined(separator: " · "))
                        }
                    }
                    DisclosureGroup(selectionText("分段耗时"), isExpanded: $expanded) {
                        ForEach(result.samples.indices, id: \.self) { i in
                            let sample = result.samples[i]
                            Text(sample.retry ? String(localized: "内核重试", table: "Overview") :
                                sample.hop == 0 ? String(localized: "首次请求", table: "Overview") :
                                String(localized: "第 \(sample.hop) 次重定向", table: "Overview")).fontWeight(.medium)
                            ForEach(sample.steps.indices, id: \.self) { j in
                                let step = sample.steps[j]
                                HStack {
                                    Text(step.phase.title).frame(width: 155, alignment: .leading)
                                    ProgressView(value: Double(step.ms), total: Double(max(result.milliseconds, step.ms, 1)))
                                        .tint(step.phase == sample.failedPhase ? theme.colors.warning : theme.colors.accent)
                                    Text(verbatim: "\(step.ms) ms").monospacedDigit().frame(width: 75, alignment: .trailing)
                                }
                            }
                        }
                    }.disclosureGroupStyle(WaylineDisclosureStyle())
                    Text(selectionText("等待阶段不能单独确定故障原因。")).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
            }
        }
    }
}
