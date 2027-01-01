import Foundation
import Observation
import WaylineApplication
import WaylineDomain

struct VerificationRequest: Identifiable {
    let id: UUID
    var seed: Connection?
    var scope: VerificationScope?
    var invalidScope = false

    func initialScope(for rule: PersonalRule) -> VerificationScope? {
        if let scope {
            return scope.fits(rule, processes: seed.map { [$0.process] } ?? []) ? scope : nil
        }
        return seed.flatMap { VerificationScope($0, for: rule) }
    }
}

struct VerificationComparison {
    let earlier: PersonalRule
    let current: PersonalRule
    let evidence: RuleComparison.Evidence
    var observed: Int?
}

struct VerificationCheck {
    enum Action { case locate(UUID), edit(UUID), promote(RulePromotion), overview, settings, wait, connection(UUID?), proxy(String) }
    let rule: PersonalRule
    let outlet: RuleOutlet
    let target: String?
    let memberTargets: [UUID: String]
    let revision: UUID?
    let session: Date?
    var issue: String?
    var action: Action?
    var comparison: VerificationComparison?
    var overlap: String?
    var invalidOutlet = false
    var unavailable: PersonalRule?
    let profile: String

    @MainActor init(_ model: OverviewModel, request: VerificationRequest, missing: Set<UUID>) {
        profile = model.label(model.profile)
        let personal = model.personal
        let rows = personal.value.editableRules
        let owner = rows.parent(of: request.id)
        let current = rows.rule(id: request.id)
        rule = current ?? PersonalRule(id: request.id)
        let active = [rule].resolvedRules.filter(\.participatesInRouting)
        let outlets = active.map { model.outlet($0.exit) }
        let mixed = Set(active.map(\.exit)).count > 1
        outlet = mixed ? RuleOutlet(title: String(localized: "按成员设置", table: "Rules"), glyph: .system("arrow.triangle.branch"))
            : model.outlet(active.first?.exit ?? rule.exit)
        if let local = model.local {
            revision = local.verifiedRevision
            session = local.status?.sessionStarted
        } else {
            revision = personal.snapshotRevision
            session = model.started
        }
        if let bindings = model.local == nil ? model.previewTargets : model.effective?.personal {
            let ids = Set(active.map(\.id))
            let targets = bindings.filter { ids.contains($0.id) }
            memberTargets = Dictionary(targets.map { ($0.id, $0.target) }, uniquingKeysWith: { first, _ in first })
            target = memberTargets.count == ids.count ? targets.first?.target : nil
        } else {
            memberTargets = [:]
            target = model.local == nil ? "preview" : nil
        }
        let exitOwner = rule.hasCustomExit ? rule.id : owner?.id ?? rule.id
        unavailable = active.first { missing.contains($0.id) }
        if current == nil {
            issue = String(localized: "规则已移除。", table: "Rules")
            action = .wait
        } else if personal.paused {
            issue = String(localized: "分流规则已暂停，请先在规则页恢复。", table: "Rules")
            action = .locate(rule.id)
        } else if !rule.enabled || owner?.enabled == false {
            issue = String(localized: "规则或所属规则组已停用，请先启用。", table: "Rules")
            action = .locate(owner?.enabled == false ? owner?.id ?? rule.id : rule.id)
        } else if active.isEmpty {
            issue = String(localized: "没有可验证的条件，请添加地址或启用组内规则。", table: "Rules")
            action = .locate(rule.id)
        } else if let failure = model.ruleFailure {
            issue = model.local?.configurationFailure ?? failure.message
            invalidOutlet = failure.isOutlet && (failure.id == exitOwner || active.contains { $0.id == failure.id })
            action = invalidOutlet ? .edit(failure.id) : .locate(failure.id)
        } else if let broken = active.first(where: { $0.missingServiceData || $0.issue != nil }) {
            issue = broken.issue ?? String(localized: "缺少服务数据，请检查服务库。", table: "Rules")
            action = .edit(broken.id)
        } else if outlets.contains(where: \.checking) || personal.busy || model.local?.applying == true {
            issue = String(localized: "正在检查并应用配置，请稍候。", table: "Rules")
            action = .wait
        } else if let index = outlets.firstIndex(where: \.invalid) {
            issue = String(localized: "请检查出口来源、代理链或策略组成员。", table: "Rules")
            invalidOutlet = true
            action = .edit(active[index].hasCustomExit ? active[index].id : exitOwner)
        } else if let unavailable, active.allSatisfy({ missing.contains($0.id) && $0.applications.count == 1 }) {
            issue = String(localized: "应用已移动或不可用，请重新绑定。", table: "Rules")
            action = .edit(unavailable.id)
        } else if session == nil {
            issue = String(localized: "本地代理未运行，请在概览检查运行状态。", table: "Rules")
            action = .overview
        } else if revision == nil || target == nil {
            issue = model.local?.configurationFailure ?? model.compositionIssue?.message
                ?? String(localized: "尚未确认内核已加载最新配置。", table: "Rules")
            action = .overview
        } else if let affected = active.first(where: { personal.coverage[$0.id] != nil }),
                  let warning = personal.coverage[affected.id], let previous = rows.rule(id: warning.earlier) {
            comparison = VerificationComparison(earlier: previous, current: affected,
                                                evidence: warning.complete ? .complete : .partial)
            let message = warning.complete ? String(localized: "前序规则覆盖了全部条件，仍可观察实际命中。", table: "Rules")
                : String(localized: "与前序规则部分重叠，仍可观察实际命中。", table: "Rules")
            overlap = rule.isGroup ? affected.name + " · " + message : message
        }
    }
}

@MainActor @Observable final class VerificationRun {
    let check: VerificationCheck
    let rules: [PersonalRule]
    private let nodeSources: [ConfigurationCatalog]
    private(set) var evidence: RuleVerification
    var deadline = ContinuousClock.now.advanced(by: .seconds(60))
    private let generation: UUID
    private var baseline: [UUID: UInt64]?

    init?(_ check: VerificationCheck, model: OverviewModel, scope: VerificationScope) {
        guard check.issue == nil, let revision = check.revision, let session = check.session, let target = check.target else { return nil }
        self.check = check
        generation = model.generation
        rules = model.personal.value.editableRules
        // Resolve same-named nodes against the catalogs at the start, even after an interruption.
        if [check.rule].resolvedRules.contains(where: { if case .node = $0.exit { true } else { false } }) {
            nodeSources = model.configurations
        }
        else { nodeSources = [] }
        model.refreshConnections()
        evidence = RuleVerification(rule: check.rule, target: target, memberTargets: check.memberTargets, revision: revision, session: session,
                                    start: .now, scope: scope, existing: model.connections.active)
        model.local?.verification = self
    }

    func nodeSource(for row: Connection) -> String? {
        guard row.revision == evidence.revision, row.session == evidence.session,
              row.exit.result == .proxy, let id = row.outletIDs.first else { return nil }
        return nodeSources.first { $0.node(id: id) != nil }?.label
    }

    func current(_ model: OverviewModel) -> Bool {
        guard generation == model.generation else { return false }
        if let local = model.local { return local.verifiedRevision == evidence.revision && local.status?.sessionStarted == evidence.session }
        return model.personal.snapshotRevision == evidence.revision && model.started == evidence.session
    }

    /// A different exit, a candidate list, or a static overlap does not identify an earlier hit.
    func comparison(for record: RuleVerification.Record) -> VerificationComparison? {
        let row = record.row
        guard record.finding == .otherRule, row.origin == .personal, row.candidates.isEmpty,
              row.candidateRuleIDs.isEmpty, let id = row.ruleID, let target = record.member else { return nil }
        let ordered = rules.resolvedRules
        guard let index = ordered.firstIndex(where: { $0.id == id }),
              let position = ordered.firstIndex(where: { $0.id == target }), index < position else { return nil }
        // Beyond the retention limit the example remains valid, but a count would be a lower bound.
        let observed = evidence.counts.total == evidence.records.count ? evidence.records.count {
            $0.finding == .otherRule && $0.row.ruleID == id && $0.member == target
        } : nil
        return VerificationComparison(earlier: ordered[index], current: ordered[position], evidence: .recorded, observed: observed)
    }

    var uniformlyUnknownExit: Bool {
        evidence.result == .unknown && evidence.counts.total > 0 &&
            evidence.counts.total == evidence.records.count && evidence.records.allSatisfy { $0.finding == .uncertainOutlet }
    }

    func missedSample() { evidence.missedSample() }

    func receive(_ rows: [Connection], model: OverviewModel, revision: UUID) {
        guard evidence.result == .observing else { return }
        guard current(model), ContinuousClock.now < deadline else { finish(model); return }
        guard revision == evidence.revision else { evidence.missedSample(); return }
        evidence.observe(rows)
    }

    func monitor(_ model: OverviewModel) async {
        async let read: Void = readBaseline(model)
        while !Task.isCancelled && evidence.result == .observing {
            if !current(model) || ContinuousClock.now >= deadline { finish(model); break }
            if model.local == nil {
                model.refreshConnections()
                let ended = model.connections.recent.filter { $0.started >= evidence.start }
                receive(model.connections.active + ended, model: model, revision: model.personal.snapshotRevision)
            }
            try? await Task.sleep(for: .seconds(1))
        }
        await read
    }

    private func readBaseline(_ model: OverviewModel) async {
        guard evidence.scope == .init() else { return }
        baseline = try? await model.local?.engine.ruleHits(revision: evidence.revision)
    }

    func finish(_ model: OverviewModel) {
        guard evidence.result == .observing else { return }
        if model.local?.verification === self { model.local?.verification = nil }
        evidence.finish(interrupted: !current(model))
        guard evidence.result == .empty || evidence.result == .unknown, let baseline, let engine = model.local?.engine else { return }
        let revision = evidence.revision
        Task { [weak self] in
            if let after = try? await engine.ruleHits(revision: revision), let self, current(model) {
                evidence.compareHits(before: baseline, after: after)
            }
        }
    }
}
