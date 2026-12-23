import Observation
import WaylineDomain

/// Lazy display values only. All observable inputs are main-actor settings or editors.
/// Invalidate synchronously on willSet, then read the new inputs on the next request.
@MainActor @Observable
private final class DisplayValue<Value> {
    @ObservationIgnored private(set) var cached: Value?
    private var revision = 0

    func read(_ compute: () -> Value) -> Value {
        _ = revision
        if let cached { return cached }
        let result = withObservationTracking(compute, onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.cached = nil
                self?.revision += 1
            }
        })
        cached = result
        return result
    }
}

/// One per settings session. Saving, starting and explicit inspections bypass this object.
@MainActor
public final class SettingsPresentation {
    private let drafts: SettingsDrafts
    private let dirty = DisplayValue<[SettingsDrafts.Page]>()
    private let search = DisplayValue<SearchIndex>()
    private var lastSaved: DiagnosticInput?
    private var inputs = [DiagnosticInput.Scope: DisplayValue<Snapshot>]()
    private var failures = [SettingsDrafts.Page: DisplayValue<SettingsDrafts.Failure?>]()

    public init(drafts: SettingsDrafts) { self.drafts = drafts }

    public var changed: [SettingsDrafts.Page] { dirty.read { drafts.changed } }

    public func failure(for page: SettingsDrafts.Page) -> SettingsDrafts.Failure? {
        let entry = failures[page] ?? DisplayValue<SettingsDrafts.Failure?>()
        if failures[page] == nil { failures[page] = entry }
        return entry.read { drafts.failure(for: page) }
    }

    // A port check can change the rows without changing any parsed parameter.
    @MainActor final class Snapshot {
        let input: DiagnosticInput
        private var statuses: [ListenerPorts.Kind: PortAvailability]?
        private var evaluated: [SettingsDiagnostic]?

        init(_ input: DiagnosticInput) { self.input = input }

        func rows(ports: PortReport?) -> [SettingsDiagnostic] {
            if let evaluated, statuses == ports?.results { return evaluated }
            let rows = input.evaluate(ports: ports)
            statuses = ports?.results
            evaluated = rows
            return rows
        }
    }

    func snapshot(_ scope: DiagnosticInput.Scope) -> Snapshot {
        let entry = inputs[scope] ?? DisplayValue<Snapshot>()
        if inputs[scope] == nil { inputs[scope] = entry }
        return entry.read {
            let capture = source(for: .capture, in: scope)
            let kernel = source(for: .core, in: scope)
            let input = drafts.diagnosticInput(scope, captureSource: capture, kernelSource: kernel)
            if scope == .saved { lastSaved = input }
            return Snapshot(input)
        }
    }

    // Saved inputs never depend on a draft. Each page overlays only its own values.
    // The combined scope can therefore reuse those pages, never the other way round.
    private func source(for page: SettingsDrafts.Page, in scope: DiagnosticInput.Scope) -> DiagnosticInput? {
        switch scope {
        case .saved: lastSaved
        case .page(let active): active == page ? nil : snapshot(.saved).input
        case .combined: snapshot(changed.contains(page) ? .page(page) : .saved).input
        }
    }

    public func rows(for page: SettingsDrafts.Page?) -> [SettingsDiagnostic] {
        let scope: DiagnosticInput.Scope = if let page, changed.contains(page) { .page(page) } else { .saved }
        let current = snapshot(scope)
        return current.rows(ports: drafts.store.latestPorts(for: current.input.listeners))
    }

    public func problems(_ category: SettingsCategory) -> [SettingsDiagnostic] {
        guard category.draftPage != nil || category == .general || category == .advanced else { return [] }
        return rows(for: category.draftPage).filter { row in
            (row.level == .error || row.level == .warning) &&
                row.targets.contains { $0.category == category.rawValue }
        }
    }

    public func resolvedTogether(_ rule: SettingsDiagnostic.Rule) -> Bool {
        guard !changed.isEmpty else { return false }
        let combined = snapshot(.combined)
        guard combined.input.listeners != nil || rule == .ipv6 || rule == .detection else { return false }
        let rows = combined.rows(ports: drafts.store.latestPorts(for: combined.input.listeners))
        if rule == .listeners && rows.contains(where: { $0.id == .protocols && $0.level == .error }) { return false }
        return !rows.contains { $0.id == rule && $0.level != .passed }
    }

    public func staleReason(for report: SettingsReport, scope: DiagnosticInput.Scope) -> String? {
        if report.input != snapshot(scope).input { return String(localized: "检查范围或配置已变化，请重新检查。", table: "Settings") }
        if report.portsChanged(comparedWith: drafts.store.latestPorts(for: report.input.listeners)) {
            return String(localized: "端口状态已变化，请重新检查。", table: "Settings")
        }
        return nil
    }

    private final class SearchIndex {
        let index: SettingsSearch
        var last: (query: String, coreName: String, hits: [SettingsSearch.Hit])?
        init(_ index: SettingsSearch) { self.index = index }
    }

    public func clearQuery() { search.cached?.last = nil }

    public func results(_ query: String, coreName: String = "") -> [SettingsSearch.Hit] {
        let current = search.read {
            var levels = [SettingID: Set<SettingsDiagnostic.Level>]()
            for category in SettingsCategory.allCases {
                for row in problems(category) {
                    for target in row.targets where target.category == category.rawValue {
                        levels[row.field(for: target), default: []].insert(row.level)
                    }
                }
            }
            return SearchIndex(SettingsSearch(drafts: drafts, levels: levels, changed: changed))
        }
        if let last = current.last, last.query == query, last.coreName == coreName { return last.hits }
        let hits = current.index.results(query, coreName: coreName)
        current.last = (query, coreName, hits)
        return hits
    }
}
