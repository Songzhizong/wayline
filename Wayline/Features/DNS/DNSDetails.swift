import SwiftUI
import WaylineDomain
import WaylineBridgeMihomo

enum DNSTestHistory: Equatable {
    case empty, failed
    case single(attempt: Int, ms: Int)
    case trend([Int])

    init(_ samples: [Int]) {
        let values = samples.filter { $0 >= 0 }
        if values.count > 1 {
            self = .trend(values)
        } else if let index = samples.firstIndex(where: { $0 >= 0 }) {
            self = .single(attempt: index + 1, ms: samples[index])
        } else {
            self = samples.isEmpty ? .empty : .failed
        }
    }
}

extension DNSPage {
    private var detailLayout: AnyLayout {
        compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: m.medium))
            : AnyLayout(HStackLayout(alignment: .top, spacing: m.large))
    }

    private func info(_ label: String, _ value: String) -> some View {
        WaylineInfoRow(label, column: 96) {
            Text(verbatim: value.isEmpty ? "—" : value).textSelection(.enabled)
        }
    }

    func serverDetails(_ server: DNSServer) -> some View {
        let linked = settings.rules.filter { $0.server == server.id || $0.backup == server.id }
        let results = samples[server.id] ?? []
        return detailLayout {
            VStack(alignment: .leading, spacing: m.medium) {
                info(String(localized: "引导地址", table: "DNS"), server.bootstrap.isEmpty ? String(localized: "跟随策略", table: "DNS") : server.bootstrap)
                info(String(localized: "关联规则", table: "DNS"), linked.isEmpty ? String(localized: "无") : linked.map(\.name).joined(separator: "、"))
                HStack(spacing: m.medium) {
                    WaylineCopyButton(title: String(localized: "复制地址", table: "DNS")) { server.address }
                    Button("编辑", systemImage: "pencil") { panel = .server(server) }.disabled(model.readOnly)
                }.buttonStyle(.waylineSecondary).controlSize(.small)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            VStack(alignment: .leading, spacing: m.small) {
                switch DNSTestHistory(results) {
                case .empty:
                    Text("测速历史", tableName: "DNS").fontWeight(.medium)
                    Text("未测速").foregroundStyle(c.muted)
                case .failed:
                    Text("测速历史", tableName: "DNS").fontWeight(.medium)
                    Text("暂无成功的测速记录", tableName: "DNS").foregroundStyle(c.muted)
                case let .single(attempt, ms):
                    Text("测速历史", tableName: "DNS").fontWeight(.medium)
                    HStack {
                        Image(systemName: "clock").foregroundStyle(c.accent).accessibilityHidden(true)
                        Text("第 \(attempt) 次", tableName: "DNS")
                        Spacer()
                        Text(verbatim: "\(ms) ms")
                    }.monospacedDigit()
                    theme.listDivider
                    Text("再测一次即可查看趋势", tableName: "DNS").font(f.compactBody).foregroundStyle(c.muted)
                case let .trend(values):
                    Text("最近 \(results.count) 次测速", tableName: "DNS").foregroundStyle(c.muted)
                    DNSGraph(values: values)
                    if let low = values.min(), let high = values.max() {
                        HStack {
                            Text("最低 \(low) ms", tableName: "DNS")
                            Spacer()
                            Text("平均 \(values.reduce(0, +) / values.count) ms", tableName: "DNS")
                            Spacer()
                            Text("最高 \(high) ms", tableName: "DNS")
                        }.font(f.compactBody).monospacedDigit()
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(m.large)
    }
}
