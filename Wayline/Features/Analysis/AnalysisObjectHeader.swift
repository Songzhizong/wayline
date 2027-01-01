import SwiftUI
import WaylineApplication
import WaylineDomain
import WaylinePersistence

struct AnalysisObjectHeader: View {
    let state: AnalysisNavigation
    let labels: AnalysisLabels
    let row: TrafficSummary
    let snapshot: AnalysisSnapshot
    let navigate: (Destination) -> Void
    @ViewState private var editor: RuleSheet?
    @ViewState private var selection: SelectionRequest?

    private var model: OverviewModel { labels.model }
    private var field: TrafficDimension { state.query.field }
    private var key: String { row.key }
    private var services: RoutingServices { model.personal.value.services }
    private var editable: Bool { model.personal.document != nil && !model.personal.busy && model.personal.failure == nil }
    private var subtitle: String {
        switch field {
        case .site: return field.title + " · " + TrafficDimension.subdomain.title + " " + snapshot.targets.identifiedCount.formatted()
        case .path: return labels.source(key) + " · " + labels.region(key).regionLabel
        case .service: return labels.subtitle(field, key) + " · " + analysisText("服务库")
        default: return field.title
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            labels.icon(field, key, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(labels.name(field, key)).font(.title2.bold()).textSelection(.enabled)
                Text(subtitle).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle).help(labels.name(field, key) + "\n" + subtitle)
            Spacer(minLength: 0)
            switch field.tab {
            case .websites: websiteActions
            case .services: serviceActions
            case .exits: exitActions
            default: EmptyView()
            }
        }
        .sheet(item: $editor) { request in
            PersonalRuleEditor(model: model, request: request) { _ in editor = nil }
        }
        .sheet(item: $selection) { ServiceSelectionView(model: model, request: $0) }
    }

    private var ranges: [RuleAddressRange] {
        if ServerRegion.isIP(key) { return [.exact(key)] }
        return RuleDomainScopes.bundled.choices(for: key)
    }

    @ViewBuilder private var websiteActions: some View {
        Button(analysisText("创建规则")) {
            var rule = PersonalRule()
            rule.addresses = ranges.first?.addresses ?? []
            editor = RuleSheet(rule: rule, revision: model.personal.value.ruleSet.revision, ranges: ranges)
        }.buttonStyle(.waylineSecondary).disabled(!editable || ranges.isEmpty)
        Menu {
            Button(analysisText("查看当前连接")) {
                let sources = state.query.filters[.app]
                let names = sources?.sorted().map { labels.name(.app, $0) } ?? []
                state.connections = .init(sources: sources, field: field, target: key, label: (names + [key]).joined(separator: " · "))
                navigate(.connections)
            }
            Section(analysisText("服务")) {
                ForEach(snapshot.services, id: \.key) { service in
                    Button(labels.name(.service, service.key)) {
                        state.open(.service, key: service.key, from: key)
                    }
                }
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(analysisText("更多操作"))
    }

    private var serviceRule: PersonalRule {
        var rule = PersonalRule()
        rule.serviceIDs = [key]
        rule.name = services.name(key)
        return rule
    }

    private func verify(_ rule: PersonalRule) {
        model.verificationJump = .init(id: rule.id)
        navigate(.rules)
    }

    @ViewBuilder private var serviceActions: some View {
        if services.entries[key] != nil && !services.retired.contains(key) {
            let target = ServiceSelection.target(for: serviceRule, in: services, saved: model.targets)
            let rules = ServiceSelection.related(model.personal.value.editableRules, service: key,
                                                 host: target.flatMap(ServiceSelection.host) ?? "")
            Button(analysisText("服务选线")) {
                if let target { selection = SelectionRequest(target: target) }
            }.buttonStyle(.waylineSecondary).disabled(target == nil)
                .help(analysisText(target == nil ? "没有已确认的检测目标" : "服务选线"))
            if rules.isEmpty {
                Button(analysisText("创建规则")) {
                    editor = RuleSheet(rule: serviceRule, revision: model.personal.value.ruleSet.revision)
                }.buttonStyle(.waylineSecondary).disabled(!editable)
            } else if rules.count == 1, let rule = rules.first {
                VerificationButton { verify(rule) }
            } else {
                Menu {
                    ForEach(rules, id: \.id) { rule in Button(rule.name) { verify(rule) } }
                } label: {
                    Label(VerificationButton.title, systemImage: VerificationButton.symbol)
                }.fixedSize()
            }
            Button(analysisText("服务库"), systemImage: "ellipsis.circle") {
                model.serviceJump = key
                navigate(.rules)
            }.buttonStyle(.waylineIcon).labelStyle(.iconOnly).help(analysisText("服务库"))
        } else if !key.isEmpty && !key.hasPrefix(":") {
            Text(analysisText("已移除")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var exitActions: some View {
        if field == .owner {
            Button(analysisText("查看节点") + " ›") { state.open(.path, from: key) }.buttonStyle(.link)
        } else if let node = labels.nodes[key] {
            Button(analysisText("查看节点") + " ›") {
                model.nodeJump = node
                navigate(.proxies)
            }.buttonStyle(.link)
        } else {
            Text(analysisText("无法确认")).foregroundStyle(.secondary)
        }
    }
}

struct ExitRankings: View {
    let state: AnalysisNavigation
    let snapshot: AnalysisSnapshot
    let labels: AnalysisLabels
    let key: String
    let compact: Bool

    var body: some View {
        if compact {
            ranking(.app, snapshot.apps.rows).id("apps")
            Divider()
            ranking(.service, snapshot.services).id("services")
        } else {
            HStack(alignment: .top, spacing: 14) {
                ranking(.app, snapshot.apps.rows)
                Divider()
                ranking(.service, snapshot.services)
            }.fixedSize(horizontal: false, vertical: true).id("apps")
        }
    }

    private func ranking(_ field: TrafficDimension, _ rows: [TrafficSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(analysisText(field == .app ? "使用来源" : "访问服务")).font(.headline)
            ForEach(rows.prefix(5), id: \.key) { item in
                Button {
                    state.open(field, key: item.key, from: key)
                } label: {
                    HStack {
                        labels.rowIcon(field, item.key, size: 21)
                        Text(labels.name(field, item.key)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        TrafficBar(value: item.bytes, maximum: rows.first?.bytes ?? 0).frame(maxWidth: 64)
                        Text(trafficSize(item.bytes)).monospacedDigit().fixedSize()
                    }.frame(height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).help(labels.name(field, item.key))
            }
        }
    }
}
