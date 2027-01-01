import SwiftUI
import WaylineDomain
import WaylineApplication

/// The grid uses local member IDs. A personal alias and its source can share one probe.
@MainActor @Observable
final class MemberServiceTest {
    let run: SelectionSession
    let original: MemberFilter
    var status = SelectionResultFilter.all
    private var indices = [String: Int]()

    init(model: OverviewModel, target: ServiceTarget, filter: MemberFilter) {
        original = filter
        run = SelectionSession(model, .init(target: target, scope: [], memberTest: true))
    }

    var startFailure: String {
        if ServiceSelection.host(run.target) == nil {
            return selectionText("请检查 HTTP(S) 地址、主机、端口和状态码。网址不能包含账号、密码或片段。")
        }
        let model = run.model
        if !run.ready {
            if model.power.stopping { return String(localized: "本地代理正在停止，请稍后重试。", table: "Nodes") }
            if model.waitingForNetwork { return String(localized: "正在等待网络恢复，请稍后重试。", table: "Nodes") }
            if let message = model.local?.message { return message }
            return String(localized: "代理配置尚未就绪，请稍后重试。", table: "Nodes")
        }
        return String(localized: "当前范围没有可检测的固定节点", table: "Nodes")
    }

    @discardableResult
    func measure(_ members: [ProxyMember]) -> Bool {
        guard !run.running, run.ready else { return false }
        let pairs = members.compactMap { member -> (String, String)? in
            guard member.node != nil, let id = run.model.globalID(for: member) else { return nil }
            return (member.id, id)
        }
        let choices = run.ordered(pairs.map(\.1)).filter { $0.reason == nil && !$0.reference }
        guard !choices.isEmpty else { return false }
        run.add(choices)
        let paths = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0.key) })
        let positions = Dictionary(uniqueKeysWithValues: run.selected.enumerated().map { ($0.element.key, $0.offset) })
        for (member, id) in pairs { indices[member] = paths[id].flatMap { positions[$0] } }
        let wanted = Set(paths.values)
        run.requestRun(run.selected.filter { wanted.contains($0.key) }.map(\.id), confirmed: true)
        return run.running
    }

    func row(_ id: String) -> SelectionRow? {
        guard let index = indices[id], run.rows.indices.contains(index) else { return nil }
        return run.rows[index]
    }

    var responseTimes: [String: Int] {
        indices.compactMapValues { index in
            let row = run.rows[index]
            return row.matches ? row.result?.milliseconds : nil
        }
    }

    var matchingIDs: Set<String>? {
        status == .all ? nil : Set(indices.compactMap { status.includes(run.rows[$0.value]) ? $0.key : nil })
    }
}

struct MemberResponse: View {
    @Environment(\.wayline) private var theme
    let test: MemberServiceTest
    let id: String
    let speed: KernelSettings.SpeedTest

    var body: some View {
        if let row = test.row(id) {
            value(row).fixedSize().help([test.run.target.name, row.result.flatMap {
                $0.code > 0 ? "HTTP \($0.code) · \($0.milliseconds) ms" : nil
            }, row.status, row.reason ?? row.result?.guidance].compactMap { $0 }.joined(separator: "\n"))
        } else { Text("—").foregroundStyle(theme.colors.muted) }
    }

    @ViewBuilder private func value(_ row: SelectionRow) -> some View {
        if row.matches, let result = row.result {
            Text(verbatim: row.response).font(theme.fonts.compactBody.weight(.semibold)).monospacedDigit()
                .foregroundStyle(result.milliseconds >= speed.slowMilliseconds ? theme.colors.warning : theme.colors.success)
        } else if let result = row.result, result.code > 0 {
            Text(verbatim: String(result.code)).font(theme.fonts.compactBody.weight(.semibold))
                .foregroundStyle(.white).padding(.horizontal, 7).frame(height: 21)
                .background(Color.orange, in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
        } else if test.run.running && [.waiting, .preparing, .testing].contains(row.state) {
            ProgressView().controlSize(.small)
        } else if row.pending || row.state == .stale {
            Text("—").foregroundStyle(theme.colors.muted)
        } else {
            MemberDelay(text: row.result?.state == .timeout ? String(localized: "超时") : String(localized: "失败"),
                        level: .unavailable, inline: true)
        }
    }
}

struct MemberServiceSummary: View {
    @Environment(\.wayline) private var theme
    let test: MemberServiceTest
    let scope: [ProxyMember]
    @Binding var order: MemberFilter.Order
    let retry: ([ProxyMember]) -> Void
    let close: () -> Void

    var body: some View {
        let run = test.run
        WaylineFilterBar {
            if run.running {
                let batch = run.round
                let completed = batch.filter { ![.waiting, .preparing, .testing].contains($0.state) }.count
                WaylineLoadingState(String(localized: "正在测速", table: "Nodes"), style: .inline)
                Text(verbatim: "\(completed) / \(batch.count)").monospacedDigit()
                Button("取消测速") { run.stop() }
            } else {
                let tested = scope.filter { test.row($0.id) != nil }
                let rows = tested.compactMap { test.row($0.id) }
                statistic(.matched, .success, rows)
                statistic(.unmatched, .warning, rows)
                statistic(.noResult, .error, rows)
                Button { order = order == .latency ? .original : .latency } label: {
                    Label(order == .latency ? String(localized: "默认排序") : String(localized: "按响应时间排序", table: "Nodes"),
                          systemImage: "arrow.up.arrow.down")
                }
                let failed = tested.filter { test.row($0.id)?.matches == false }
                if !failed.isEmpty {
                    Button(String(localized: "重测异常节点", table: "Nodes")) { retry(failed) }
                }
            }
            Button(action: close) { Image(systemName: "xmark.circle").foregroundStyle(theme.colors.muted) }
                .help(String(localized: "退出服务测速", table: "Nodes"))
                .accessibilityLabel(String(localized: "退出服务测速", table: "Nodes"))
        }
        .buttonStyle(.waylineGhost).controlSize(.small).font(theme.fonts.compactBody)
        .padding(.bottom, theme.metrics.medium)
    }

    private func statistic(_ filter: SelectionResultFilter, _ tone: WaylineStatusTone, _ rows: [SelectionRow]) -> some View {
        let count = rows.count(where: filter.includes)
        return MeasurementChip(title: "\(selectionText(filter.rawValue)) \(count)", tone: tone, selected: test.status == filter) {
            test.status = test.status == filter ? .all : filter
        }
    }
}
