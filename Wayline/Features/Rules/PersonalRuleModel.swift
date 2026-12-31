import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylinePersistence

@Observable @MainActor
final class PersonalRuleModel {
    private(set) var checkingNodes = Set<PersonalRule.Exit>()
    private(set) var missingNodes = Set<PersonalRule.Exit>()
    private(set) var coverage = [UUID: RuleCoverage.Warning]()
    @ObservationIgnored private var installed: PersonalRuleSet?
    @ObservationIgnored private var analysis: Task<[UUID: RuleCoverage.Warning], Never>?
    @ObservationIgnored private var checking: Task<Void, Never>?
    @ObservationIgnored private var pins = Set<PersonalRule.Exit>()
    @ObservationIgnored private var observation = UUID()

    func install(_ set: PersonalRuleSet, sources: SubscriptionStore?) {
        let sameCoverage = installed?.hasSameCoverage(as: set) == true
        guard installed?.revision != set.revision || !sameCoverage else { return }
        installed = set
        if !sameCoverage {
            analysis?.cancel()
            coverage = [:]
            if !set.rules.isEmpty {
                let work = Task.detached(priority: .utility) { RuleCoverage.warnings(set.rules) }
                analysis = work
                Task { [weak self] in
                    let result = await work.value
                    guard !work.isCancelled else { return }
                    self?.coverage = result
                }
            }
        }
        let next = Set(set.rules.exitOwners.compactMap { rule -> PersonalRule.Exit? in
            if case .node = rule.exit { return rule.exit }
            return nil
        })
        guard next != pins, let sources else { return }
        pins = next
        observe(sources)
    }

    private func observe(_ sources: SubscriptionStore) {
        checking?.cancel()
        let token = UUID()
        observation = token
        checkingNodes = pins
        missingNodes = []
        guard !pins.isEmpty else { return }
        var owners = Set<UUID>()
        for case .node(let id, _) in pins { owners.insert(id) }
        let items = withObservationTracking {
            _ = sources.revisions
            _ = sources.loadFailed
            return sources.items.filter { owners.contains($0.id) }
        } onChange: { [weak self, weak sources] in
            Task { @MainActor in
                guard let self, let sources, self.observation == token else { return }
                self.observe(sources)
            }
        }
        checking = Task { [weak self, pins] in
            var missing = pins
            for item in items {
                guard !Task.isCancelled else { return }
                guard !sources.loadFailed, let source = try? await sources.catalog(for: item),
                      !source.blocked else { continue }
                for row in source.personalEndpoints { missing.remove(.node(source: item.id, name: row.title)) }
            }
            guard let self, !Task.isCancelled, observation == token else { return }
            checkingNodes = []
            missingNodes = missing
        }
    }

    func save(_ rows: [PersonalRule], in library: PersonalLibrary, files: PersonalFiles?,
              expected: Data?, sources: SubscriptionStore?, catalog: PersonalCatalog?) async throws -> (PersonalLibrary, Data?) {
        // A detached member keeps its inherited exit and effective switch. A
        // missing source still blocks re-enabling it or binding another exit.
        let existing = library.rules.filter(\.isGroup) + library.rules.resolvedRules
        let previous = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var required = [UUID:Set<String>]()
        for row in rows.exitOwners {
            let old = previous[row.id]
            guard row.exit != old?.exit || (row != old && row.usesRuleExit) else { continue }
            if case .node(let id, let name) = row.exit { required[id, default: []].insert(name) }
            if case .personal(let id) = row.exit, catalog?.missing.contains(id) == true {
                throw SourceIssue.invalid(String(localized: "个人代理引用已失效，请先修复出口。", table: "Proxies"))
            }
        }
        let revisions = sources?.revisions
        for (id, names) in required {
            guard let sources, !sources.loadFailed, !sources.busy.contains(id),
                  let item = sources.items.first(where: { $0.id == id }) else { throw SourceIssue.stale }
            let source = try await sources.catalog(for: item)
            guard !source.blocked, !sources.busy.contains(id), !sources.loadFailed, names.isSubset(of: source.personalEndpoints.map(\.title))
            else { throw SourceIssue.invalid(String(localized: "配置节点不可用，请重新选择。", table: "Proxies")) }
        }
        for id in required.keys {
            guard revisions?[id] == sources?.revisions[id], sources?.busy.contains(id) == false else {
                throw SourceIssue.stale
            }
        }
        return try await Task.detached {
            let next = try library.replacingRules(rows)
            return (next, try files?.saveRules(next, expected: expected))
        }.value
    }
}
