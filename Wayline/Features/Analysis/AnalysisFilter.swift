import SwiftUI
import WaylineDomain
import WaylinePersistence

extension DateInterval {
    var analysisLabel: String {
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: start, to: end)
    }
}

struct AnalysisDates: View {
    @ViewState private var start: Date
    @ViewState private var end: Date
    let history: TrafficHistory
    @ViewState private var aligned: (dates: [Date], range: DateInterval?, step: Int)?
    @ViewState private var unavailable = false
    let earliest: Date?
    let apply: (DateInterval) -> Void

    init(range: DateInterval, history: TrafficHistory, earliest: Date?, apply: @escaping (DateInterval) -> Void) {
        // The date pickers only display minutes. Hidden seconds would exclude an aligned start bucket.
        let calendar = Calendar.current
        _start = State(initialValue: calendar.dateInterval(of: .minute, for: range.start)?.start ?? range.start)
        let end = min(range.end, Date.now)
        _end = State(initialValue: calendar.dateInterval(of: .minute, for: end)?.start ?? end)
        self.history = history
        self.earliest = earliest
        self.apply = apply
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let earliest { Text(analysisText("最早记录") + "  " + earliest.formatted()).foregroundStyle(.secondary) }
            DatePicker(analysisText("开始"), selection: $start, in: ...Date.now)
            DatePicker(analysisText("结束"), selection: $end, in: ...Date.now)
            let current = aligned?.dates == [start, end] ? aligned : nil
            if let current {
                Text(analysisText(current.step == 3600 ? "按整小时统计" : "按完整的 5 分钟统计"))
                Text(current.range?.analysisLabel ?? analysisText("请选择至少一个完整时段"))
                    .font(.callout).foregroundStyle(.secondary)
            } else if unavailable { Text(analysisText("网络统计不可用")) }
            Button(analysisText("应用范围")) {
                if let range = current?.range { apply(range) }
            }.keyboardShortcut(.defaultAction).disabled(current?.range == nil)
        }.padding()
        .task(id: [start, end]) {
            let dates = [start, end]
            unavailable = false
            do {
                let result = try await history.historicalInterval(from: start, to: end)
                try Task.checkCancellation()
                aligned = (dates, result.range, result.step)
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
    }
}

struct AnalysisFilter: View {
    let history: TrafficHistory
    let labels: AnalysisLabels
    let state: AnalysisNavigation
    @ViewState private var dimension = TrafficDimension.app
    @ViewState private var rows = [TrafficSummary]()
    @ViewState private var limit = 100
    @ViewState private var failed = false
    @ViewState private var loading = true
    @ViewState private var more = false
    private let fields: [TrafficDimension] = [.app, .target, .service, .path, .result]

    var body: some View {
        VStack(alignment: .leading) {
            Picker(analysisText("筛选"), selection: Binding(get: { dimension }, set: { next in
                guard next != dimension else { return }
                rows.removeAll()
                more = false
                loading = true
                limit = 100
                dimension = next
            })) {
                ForEach(fields, id: \.self) { Text($0.title).tag($0) }
            }
            Divider()
            WaylineScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if loading { ProgressView() }
                    else if failed { Text(analysisText("网络统计不可用")) }
                    else if rows.isEmpty {
                        Text(analysisText(dimension == .target ? "网站明细仅在开启后记录" : "此范围暂无记录"))
                    }
                    ForEach(rows, id: \.key) { row in
                        let active = state.query.filters[dimension]?.contains(row.key) == true
                        Button {
                            if active {
                                state.query.filters[dimension]?.remove(row.key)
                                if state.query.filters[dimension]?.isEmpty == true { state.query.filters[dimension] = nil }
                            } else {
                                state.query.filters[dimension, default: []].insert(row.key)
                            }
                        } label: {
                            HStack {
                                Image(systemName: active ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                    .accessibilityHidden(true)
                                if dimension == .app { labels.icon(.app, row.key, size: 18) }
                                Text(labels.name(dimension, row.key)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(trafficSize(row.bytes)).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                    }
                    if more { Button(analysisText("显示更多")) { limit += 100 } }
                }
            }
        }.padding().frame(width: 355, height: 340)
        .task(id: "\(dimension.rawValue)-\(limit)") {
            loading = true
            failed = false
            let field = dimension
            let now = Date()
            let interval = state.query.interval(now)
            var filters = state.query.filters
            filters[dimension] = nil
            do {
                let report = try await history.report(from: interval.start, to: interval.end, by: dimension,
                                                      selections: filters, limit: limit + 1, now: now)
                try Task.checkCancellation()
                guard field == dimension else { return }
                more = report.rows.count > limit
                rows = report.rows.prefix(limit).filter { dimension != .target || !$0.key.isEmpty }
            } catch {
                guard !Task.isCancelled else { return }
                rows = []
                more = false
                failed = true
            }
            loading = false
        }
    }
}
