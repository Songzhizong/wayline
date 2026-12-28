import SwiftUI
import WaylineApplication
import WaylineDomain

extension NodesViewModel.MeasurementSummary {
    func coverage(total: Int) -> String {
        if count > 0 && count < total { return String(localized: "已检测 \(count) 个", table: "Subscriptions") }
        return availability
    }

    var availability: String {
        count == 0 ? String(localized: "未检测")
            : String(localized: "\(normal + slow)/\(count) 可用", table: "Subscriptions")
    }
}

struct SubscriptionNodeFilter {
    let title: String
    let ids: Set<String>
    var excluding = false
    var snapshot: SubscriptionSnapshot?
}

struct SubscriptionHealth: View {
    @Environment(\.wayline) private var theme
    @Environment(\.waylineNotify) private var notify
    @Environment(OverviewModel.self) private var model
    let store: SubscriptionStore
    let catalog: ConfigurationCatalog
    let stacked: Bool
    let inspect: (SubscriptionNodeFilter) -> Void
    private var speed: KernelSettings.SpeedTest { model.settings.settings.kernel.speedTest }

    var body: some View {
        let nodes = catalog.subscriptionNodes
        let summary = model.nodes.summary(for: nodes, speed: speed)
        let snapshot = store.lastChecks[catalog.id].flatMap { $0.matches(catalog) ? $0 : nil }
        let partial = summary.count > 0 && summary.count < catalog.summary.nodes
        let historical = snapshot != nil && (summary.count < catalog.summary.nodes ||
            (summary.latest ?? .distantPast) > (snapshot?.date ?? .distantFuture))
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        WaylineCard {
            layout {
                availability(nodes, summary, partial: partial && historical)
                Divider()
                regions(nodes, coverage: partial && historical)
            }
            if historical, let snapshot {
                let failures = snapshot.anomalies
                ViewThatFits(in: .horizontal) {
                    HStack {
                        lastCheckLabel(snapshot)
                        Spacer()
                        lastCheckResult(snapshot, failures)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        lastCheckLabel(snapshot)
                        lastCheckResult(snapshot, failures)
                    }
                }
                .font(theme.fonts.compactBody).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.colors.muted.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .task(id: catalog.snapshotID) {
            do { try await store.loadLastCheck(for: catalog) }
            catch { if !Task.isCancelled { notify(String(localized: "未能读取上次检测快照。", table: "Subscriptions"), .warning) } }
        }
    }

    private func lastCheckLabel(_ snapshot: SubscriptionSnapshot) -> some View {
        HStack {
            Label(String(localized: "上次完整检测", table: "Subscriptions"), systemImage: "clock.arrow.circlepath")
            Text(subscriptionTime(snapshot.date)).foregroundStyle(theme.colors.muted)
        }.fixedSize()
    }

    private func lastCheckResult(_ snapshot: SubscriptionSnapshot, _ failures: Set<String>) -> some View {
        let total = snapshot.results.count
        return HStack(spacing: 14) {
            Text("\(total - failures.count)/\(total) 可用", tableName: "Subscriptions")
            Text("异常 \(failures.count)", tableName: "Subscriptions")
            if !failures.isEmpty {
                Button(String(localized: "查看上次异常", table: "Subscriptions")) {
                    inspect(.init(title: String(localized: "上次异常", table: "Subscriptions") + " · " +
                        subscriptionTime(snapshot.date), ids: failures, snapshot: snapshot))
                }.buttonStyle(.waylineGhost)
            }
        }
    }

    private func availability(_ targets: [ProxyNode], _ summary: NodesViewModel.MeasurementSummary, partial: Bool) -> some View {
        let total = catalog.summary.nodes
        let values = [summary.normal, summary.slow, summary.retry.count, max(0, total - summary.count)]
        let colors = [theme.colors.success, theme.colors.warning, theme.colors.error, theme.colors.muted.opacity(0.4)]
        let labels = [String(localized: "正常"), String(localized: "高延迟", table: "Subscriptions"),
                      String(localized: "异常", table: "Subscriptions"), String(localized: "未检测")]
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("节点可用性", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                if partial { WaylineTag(String(localized: "部分结果", table: "Subscriptions"), kind: .highlighted) }
                if let latest = summary.latest {
                    Text(subscriptionTime(latest)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted).lineLimit(1)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                if partial {
                    Text(verbatim: "\(summary.count) / \(total)").font(theme.fonts.largeMetric)
                    Text("已检测", tableName: "Subscriptions")
                } else if summary.count > 0 {
                    let rate = Double(summary.normal + summary.slow) / Double(summary.count)
                    Text(rate.formatted(.percent.precision(.fractionLength(0...1)))).font(theme.fonts.largeMetric)
                }
                if !partial { Text(summary.availability).font(theme.fonts.section) }
            }
            GeometryReader { frame in
                HStack(spacing: 0) {
                    ForEach(values.indices, id: \.self) { i in
                        colors[i].frame(width: frame.size.width * CGFloat(values[i]) / CGFloat(max(total, 1)))
                    }
                }.clipShape(Capsule())
            }.frame(height: 13)
            let columns = Array(repeating: GridItem(.flexible(), spacing: 4, alignment: .leading), count: 4)
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(values.indices, id: \.self) { index in
                    Button {
                        let ids = targets.compactMap { node -> String? in
                            let level: Int
                            switch model.nodes.measurementStatus(node.id, speed: speed) {
                            case .normal: level = 0
                            case .slow: level = 1
                            case .timeout, .failure: level = 2
                            case nil: level = 3
                            }
                            return (index == 3 ? level != 3 : level == index) ? node.id : nil
                        }
                        inspect(.init(title: labels[index], ids: Set(ids), excluding: index == 3))
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(colors[index]).frame(width: 8, height: 8)
                            Text(labels[index] + " " + values[index].formatted()).lineLimit(1).minimumScaleFactor(0.8)
                        }.font(theme.fonts.caption)
                    }.buttonStyle(.plain).disabled(values[index] == 0)
                }
            }
            if model.nodes.measuring && targets.contains(where: { model.nodes.batchIDs.contains($0.id) }) {
                SubscriptionProgress()
            } else {
                HStack {
                    Button(String(localized: "检测全部", table: "Subscriptions"), systemImage: "waveform.path.ecg") { measure(targets) }
                        .disabled(targets.isEmpty)
                    Button(String(localized: "复测异常", table: "Subscriptions"), systemImage: "arrow.clockwise") { measure(summary.retry) }
                        .disabled(summary.retry.isEmpty)
                }.buttonStyle(.waylineSecondary).controlSize(.regular).disabled(model.nodes.measuring)
            }
            Text(speed.effectiveURL).lineLimit(1).truncationMode(.middle).font(theme.fonts.caption)
                .foregroundStyle(theme.colors.muted).help(speed.effectiveURL)
            if total > targets.count {
                Text("可检测 \(targets.count) / \(total) 个原始节点", tableName: "Subscriptions")
                    .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func regions(_ nodes: [ProxyNode], coverage: Bool) -> some View {
        let groups = Dictionary(grouping: nodes, by: { model.personal.region($0).regionLabel })
        let keys = groups.keys.sorted {
            let a = groups[$0]?.count ?? 0, b = groups[$1]?.count ?? 0
            return a == b ? $0 < $1 : a > b
        }
        let maxCount = groups.values.map(\.count).max() ?? 1
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("地区分布", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                Spacer()
                Text(coverage ? String(localized: "已检测 / 总数", table: "Subscriptions") : String(localized: "可用 / 总数", table: "Subscriptions")).foregroundStyle(theme.colors.muted).font(theme.fonts.caption)
            }
            if keys.isEmpty {
                Text("暂无节点", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
            }
            ForEach(keys, id: \.self) { key in
                if let members = groups[key], let first = members.first {
                    let summary = model.nodes.summary(for: members, speed: speed)
                    Button { inspect(.init(title: key, ids: Set(members.map(\.id)))) } label: {
                        HStack {
                            ServerRegionIcon(region: model.personal.region(first), size: 17)
                            Text(key).frame(width: 92, alignment: .leading).lineLimit(1).minimumScaleFactor(0.85).help(key)
                            SubscriptionBar(fraction: Double(members.count) / Double(maxCount))
                            Text((coverage ? String(summary.count) : summary.count == 0 ? "—" : String(summary.normal + summary.slow)) + "/\(members.count)")
                                .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
                        }.font(theme.fonts.compactBody)
                    }.buttonStyle(.waylineRow)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func measure(_ targets: [ProxyNode]) {
        model.checkSubscriptionNodes(targets, failed: { notify($0, .error) })
    }
}

extension OverviewModel {
    func checkSubscriptionNodes(_ targets: [ProxyNode], failed: @escaping (String) -> Void) {
        guard !targets.isEmpty else { return }
        Task {
            do { _ = try await nodes.measure(targets, concurrency: settings.settings.kernel.speedTest.concurrency) }
            catch is CancellationError {}
            catch { failed(String(localized: "测速未完成，请检查运行状态和节点是否已加载。")) }
        }
    }
}

struct SubscriptionProgress: View {
    @Environment(OverviewModel.self) private var model
    var body: some View {
        let nodes = model.nodes
        HStack {
            ProgressView(value: Double(nodes.total - nodes.pending.count), total: Double(max(1, nodes.total)))
            Text(verbatim: "\(nodes.total - nodes.pending.count)/\(nodes.total)").monospacedDigit()
            Button("停止") { nodes.cancelBatch() }.buttonStyle(.waylineSecondary).controlSize(.regular)
        }
    }
}
