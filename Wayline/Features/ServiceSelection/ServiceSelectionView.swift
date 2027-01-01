import SwiftUI
import WaylineDomain
import WaylineApplication

struct ServiceSelectionView: View {
    @Environment(\.wayline) private var theme
    @Environment(\.membershipViewport) private var viewport
    @Environment(\.dismiss) private var dismiss
    @ViewState private var run: SelectionSession
    @ViewState private var selectedTab = false
    @ViewState private var settingsExpanded = false
    @FocusState private var searching: Bool

    init(model: OverviewModel, request: SelectionRequest) {
        _run = State(initialValue: SelectionSession(model, request))
    }

    private var title: String { selectionText(run.request.quick ? "查找最快节点" : "服务选线") }

    var body: some View {
        @Bindable var run = run
        let m = theme.metrics
        GeometryReader { frame in
            let narrow = frame.size.width < 710
            let short = frame.size.height < 540
            VStack(spacing: short ? m.small : m.medium) {
                DialogHeader(size: .editor, title: title,
                    subtitle: run.model.local == nil ? String(localized: "模拟 · 未接管网络", table: "Overview") : "",
                    symbol: "point.topleft.down.to.point.bottomright.curvepath",
                    icon: AnyView(RoutingGlyph.selection.image), helpContent: AnyView(help))
                    .padding(.horizontal, m.section)
                targetBar(narrow).padding(.horizontal, m.section)
                if run.request.quick, run.request.draft?.isGroup == true {
                    Text(selectionText("仅检测当前目标，采用节点将更改整个规则组的出口。"))
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, m.section)
                }
                if let saved = run.saved {
                    SelectionSaved(run: run, id: saved)
                } else {
                    ZStack {
                        SelectionCandidates(run: run, narrow: narrow, short: short, selectedTab: $selectedTab, focus: $searching)
                            .opacity(run.showingResults ? 0 : 1).allowsHitTesting(!run.showingResults)
                            .accessibilityHidden(run.showingResults).disabled(run.showingResults)
                        if run.showingResults { SelectionResults(run: run, narrow: narrow, short: short) }
                    }.padding(.horizontal, m.section)
                    DialogFooter(error: run.message) {
                        if run.showingResults { SelectionActions(run: run, narrow: narrow) }
                        else { startBar(narrow) }
                    }
                }
            }
            .padding(.vertical, short ? m.small : m.large)
            .background {
                if !run.showingResults {
                    Button("查找") { selectedTab = false; searching = true }
                        .keyboardShortcut("f").opacity(0).accessibilityHidden(true)
                }
            }
        }
        .frame(minWidth: 494, idealWidth: min(m.workspaceWidth, max(520, viewport.width - 48)), maxWidth: .infinity,
               minHeight: 448, idealHeight: min(m.workspaceHeight, max(470, viewport.height - 24)), maxHeight: .infinity)
        .dialogSurface()
        .disabled(run.saving)
        .interactiveDismissDisabled(run.saving)
        .sheet(item: $run.confirming) { change in SelectionMemberChange(run: run, change: change) }
        .sheet(isPresented: $run.inspecting) { ServiceLibrary(model: run.model, inspect: run.service) }
        .sheet(isPresented: $run.editingTarget, onDismiss: { settingsExpanded = false }) {
            SelectionTarget(run: run, expanded: settingsExpanded)
        }
        .sheet(item: $run.detail) { item in SelectionDetail(run: run, item: item) { dismiss() } }
        .sheet(item: $run.editingService) { item in ServiceEditor(model: run.model, draft: item) }
        .sheet(item: $run.applying) { item in SelectionApply(run: run, item: item) }
        .sheet(item: $run.switching) { item in SelectionSwitch(run: run, item: item) }
        .alert(selectionText("确认批量检测"), isPresented: Binding(get: { run.confirmation != nil },
               set: { if !$0 { run.confirmation = nil } }), presenting: run.confirmation) { ids in
            Button("取消", role: .cancel) {}
            Button(selectionText("继续检测")) { run.requestRun(ids, confirmed: true) }
        } message: { ids in
            Text(String(format: selectionText("将发起 %d 项检测，可能消耗较多流量。若全部超时，请求约需 %d 秒，另计排队、准备和清理时间。"),
                        ids.count, run.estimatedTimeoutSeconds(for: ids.count)))
        }
        .onAppear { run.startQuickSelection() }
        .observeSelection(run)
        .onDisappear { run.stop(close: true) }
    }

    private var help: some View {
        WaylineHelpPopover(title: title, width: 360) {
            Text(selectionText("建议选择 3–10 个出口。每个出口将访问此网址，重定向可能访问其他主机。"))
            Text(selectionText("固定出口每次新建连接。参考路径可能复用已有连接，不参与排名。"))
            Text(selectionText("仅比较本次请求，不代表登录状态或长期表现。"))
        }
    }

    private func targetBar(_ narrow: Bool) -> some View {
        HStack(spacing: 10) {
            if !narrow { Text(selectionText("检测目标")).foregroundStyle(theme.colors.muted) }
            Button { run.editingTarget = true } label: {
                HStack {
                    ServiceIcon(item: run.target, size: 22)
                    Text(run.target.name.isEmpty ? selectionText("选择目标") : run.target.name).fontWeight(.semibold)
                    Image(systemName: "chevron.down").font(theme.fonts.caption)
                }
            }.buttonStyle(.plain)
            if !narrow { Text(run.target.address).foregroundStyle(theme.colors.muted).truncationMode(.middle) }
            Spacer(minLength: 0)
            Text(run.target.selectionSummary).font(theme.fonts.compactBody).fixedSize()
            Button {
                settingsExpanded = true
                run.editingTarget = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                    if !narrow { Text(selectionText("检测设置")) }
                }
            }.buttonStyle(.waylineGhost).accessibilityLabel(selectionText("检测设置")).help(selectionText("检测设置"))
        }.lineLimit(1).padding(.horizontal, 12).padding(.vertical, 6).waylineCardSurface(.compact)
            .disabled(run.running || run.saved != nil)
    }

    private func startBar(_ narrow: Bool) -> some View {
        HStack {
            let prompt = run.ready ? selectionText("每个出口将访问目标，跳转可能访问其他主机。不会切换节点或配置。") :
                selectionText("请在概览启动本地代理，等待配置应用或修复错误。")
            Label(prompt, systemImage: "info.circle").font(theme.fonts.caption)
                .foregroundStyle(run.ready ? theme.colors.muted : theme.colors.warning)
                .lineLimit(narrow ? 3 : 2).help(prompt)
            Spacer(minLength: 0)
            let remaining = run.items.filter { item in
                !run.rows.contains { $0.id == item.id && $0.state == .completed }
            }.map(\.id)
            DialogActions(enabled: run.ready && run.items.contains(where: { $0.reason == nil }) &&
                          ServiceSelection.host(run.target) != nil, cancel: { dismiss() },
                          primary: remaining.isEmpty && !run.rows.isEmpty ? selectionText("查看结果") :
                            remaining.isEmpty ? selectionText("开始检测") :
                            String(format: selectionText("开始检测 %d 个出口"), remaining.count)) {
                searching = false
                if remaining.isEmpty {
                    let ids = Set(run.items.map(\.id))
                    run.rows.removeAll { !ids.contains($0.id) }
                    run.selection.formIntersection(ids)
                    run.showingResults = true
                } else { run.requestRun(remaining) }
            }
        }
    }
}

extension ServiceTarget {
    var selectionSummary: String {
        [method, expected.map { "HTTP \($0)" }, "\(timeout) s"].compactMap { $0 }.joined(separator: " · ")
    }
}

struct CompareRuleButton: View {
    let model: OverviewModel
    @Binding var rule: PersonalRule
    let changed: (SelectionExit) -> Void
    @ViewState private var comparing = false

    var body: some View {
        Button(rule.isGroup ? String(localized: "比较组出口…", table: "Rules") : selectionText("比较出口…")) { comparing = true }
            .buttonStyle(.waylineGhost).controlSize(.small)
            .sheet(isPresented: $comparing) {
                ServiceSelectionView(model: model, request: .init(draft: rule, fill: { value in
                    rule.exit = value.exit
                    changed(value)
                }))
            }
    }
}

extension View {
    func observeSelection(_ run: SelectionSession) -> some View {
        self
            .onChange(of: run.sources) { run.reload() }
            .onChange(of: run.model.personal.catalog?.snapshotID) { run.reload() }
            .onChange(of: run.sourceVersions) { run.invalidate() }
            .onChange(of: run.sourceRevisions) { run.invalidate() }
            .onChange(of: run.model.local?.status?.revision) { run.reload() }
            .onChange(of: run.model.local?.status?.session) { run.invalidate() }
            .onChange(of: run.model.local?.applying) { _, applying in
                if applying == false { run.resumeAfterApply() }
            }
            .onChange(of: run.model.local?.networkRevision) { run.invalidate() }
            .onChange(of: run.model.profile) { run.reload() }
    }
}
