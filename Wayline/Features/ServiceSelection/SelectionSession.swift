import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

func selectionText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "ServiceSelection", comment: "")
}

struct SelectionRequest: Identifiable {
    let id = UUID()
    var target: ServiceTarget?
    var group: String?
    var source: String?
    var scope: [String]?
    var selected: [String] = []
    var draft: PersonalRule?
    var quick = false
    var memberTest = false
    var fill: ((SelectionExit) -> Void)?
}

struct SelectionChoice: Identifiable {
    let member: ProxyMember
    let source: String
    let owner: String
    let exit: PersonalRule.Exit?
    var alias: String?
    var dependencies = Set<UUID>()
    var reason: String?
    var tcpOnly = false
    var id: String { member.id }
    var key: String { alias ?? id }
    var reference: Bool { member == .direct || id.hasPrefix("group:") || id.isEmpty }
    var name: String { id.isEmpty ? selectionText("当前分流路径") : member.name }
    static var direct: Self { .init(member: .direct, source: selectionText("绕过代理"), owner: "", exit: .direct) }
    static var current: Self {
        .init(member: .node(.init(id: "", name: "", region: "", source: "", transport: "")),
              source: selectionText("按当前分流访问，可能直连"), owner: "", exit: nil)
    }
}

struct SelectionRow: Identifiable {
    enum State { case waiting, preparing, testing, completed, cancelled, skipped, stale }
    var choice: SelectionChoice
    var id: String { choice.id }
    var state = State.waiting
    var batch: UUID?
    var report: ServiceComparison?
    var result: ServiceResult? { state == .completed ? report?.result : nil }
    var matches: Bool { result?.state == .normal }
    var pending: Bool { state == .waiting || state == .cancelled }
    var evidence: [String] = []
    var issue: String?
    var date: Date?
}

// Keep only version identifiers in a rule draft. The comparison window and
// its results can go away before the user decides to save the rule.
struct SelectionExit {
    let exit: PersonalRule.Exit
    let isCurrent: @MainActor () -> Bool
}

private struct SelectionBasis {
    var session: UUID?
    var network: UUID?
    var version: UUID?
    var revisions = [UUID: Int]()
    var versions = [UUID: UUID]()
    var library: UUID?

    @MainActor func matches(_ item: SelectionChoice, in model: OverviewModel) -> Bool {
        guard model.local?.status?.session == session, model.local?.status?.revision == version,
              model.local?.networkRevision == network, item.reason == nil else { return false }
        if case .personal = item.exit, library != model.personal.value.revision { return false }
        let store = model.personal.sources
        return item.dependencies.allSatisfy { id in
            guard let source = model.configurations.first(where: { $0.id == id }),
                  source.version == versions[id], source.revision == revisions[id, default: 0] else { return false }
            // A replacement is published before the new catalog is ready.
            guard let store else { return true }
            return !store.loadFailed && store.revisions[id, default: 0] == source.revision &&
                store.items.contains { $0.id == id && $0.cacheID == source.version }
        }
    }
}

@Observable @MainActor
final class SelectionSession {
    private var concurrency: Int {
        model.settings.settings.kernel.speedTest.concurrencyLimit
    }
    @ObservationIgnored private var batchConcurrency = 0

    func estimatedTimeoutSeconds(for count: Int) -> Int {
        let limit = concurrency
        let rounds = (count + limit - 1) / limit
        return rounds * target.timeout
    }

    let model: OverviewModel
    let request: SelectionRequest
    let generalTarget: ServiceTarget?
    var target: ServiceTarget
    var service: String?
    var original: String
    var scope: String
    var catalog: [SelectionChoice] = []
    var selected: [SelectionChoice] = [] {
        didSet { if selected.map(\.key) != oldValue.map(\.key) { automatic = false } }
    }
    var automatic = false
    var filteredIDs: Set<String>?
    var saving = false
    var confirming: RuleSheet?
    var inspecting = false
    var suggestedID: String?
    var current = false
    var rows: [SelectionRow] = []
    var selection = Set<String>()
    var showingResults = false
    var running = false
    var stopping = false
    var message: String?
    var confirmation: [String]?
    var detail: SelectionChoice?
    var editingTarget = false
    var editingService: ServiceTarget?
    var applying: SelectionChoice?
    var switching: SelectionChoice?
    var saved: UUID?
    var savedRevision: UUID?
    var sourceRevisions: [UUID: Int] { model.personal.sources?.revisions ?? [:] }
    var sourceVersions: [UUID: UUID] {
        var result = [UUID: UUID]()
        for item in model.personal.sources?.items ?? [] { result[item.id] = item.cacheID }
        return result
    }
    var sources: [UUID] { model.configurations.map(\.snapshotID) }
    var revision: UUID? { model.local?.verifiedRevision }
    var ready: Bool {
        guard let local = model.local else { return true }
        if request.memberTest && local.status == nil {
            return local.measurementReady && !local.usingTUN && !model.power.stopping
        }
        return model.canCheck && revision != nil && !model.waitingForNetwork
    }
    var linkedGroup: String?
    var group: ProxyGroup? {
        let id = request.group ?? linkedGroup ?? model.primaryID
        return model.proxies.groups.first { $0.id == id }
    }
    var currentID: String? {
        guard let group, let member = model.proxies.selected(group), member.node != nil else { return nil }
        return model.globalID(for: member)
    }
    var items: [SelectionChoice] { selected + (current ? [.current] : []) }
    var fixed: [SelectionRow] { rows.filter { !$0.choice.reference } }
    var round: [SelectionRow] { fixed.filter { $0.batch == batch } }
    var fastest: SelectionRow? { running ? nil : bestSoFar }
    var bestSoFar: SelectionRow? {
        return fixed.filter(\.matches).min { ($0.result?.milliseconds ?? .max) < ($1.result?.milliseconds ?? .max) }
    }
    var chosen: SelectionRow? { selection.count == 1 ? rows.first { selection.contains($0.id) } : nil }
    var applicableChoice: SelectionChoice? {
        guard let chosen, chosen.matches, ready, valid(chosen.choice) else { return nil }
        return chosen.choice
    }
    var monitoredTarget: ServiceTarget? {
        model.targets.first { $0.id == target.id && $0.address == target.address && !$0.outlet.isEmpty }
    }
    var services: RoutingServices { model.personal.value.services }
    var initialIDs: [String]? { request.scope }
    @ObservationIgnored private var queue: ArraySlice<String> = []
    @ObservationIgnored private var active = [String: Task<Void, Never>]()
    @ObservationIgnored private var preparation: Task<ServiceProbe, Error>?
    @ObservationIgnored private var standalone: Task<NodeMeasurement, Error>?
    @ObservationIgnored private var basis = SelectionBasis()
    @ObservationIgnored private var batch = UUID()
    @ObservationIgnored private var closed = false

    init(_ model: OverviewModel, _ request: SelectionRequest) {
        self.model = model
        self.request = request
        let services = model.personal.value.services
        var initial: ServiceTarget
        if request.quick, let rule = request.draft {
            let speed = model.settings.settings.kernel.speedTest
            var general = ServiceTarget(selectionText("通用测速"), speed.effectiveURL)
            general.timeout = min(speed.timeout, 30)
            generalTarget = general
            initial = ServiceSelection.target(for: rule, in: services, saved: model.targets) ?? general
        } else {
            generalTarget = nil
            let matches = (request.draft.map { [$0].resolvedRules } ?? []).flatMap { $0.serviceIDs ?? [] }
            let targets = model.targets + ServiceTarget.presets
            let linked = targets.first { target in
                ServiceSelection.service(for: target, in: services).map(matches.contains) == true
            }
            initial = request.target ?? (request.draft == nil ? targets.first : matches.count == 1 ? linked : nil) ?? ServiceTarget()
        }
        original = initial.outlet
        initial.outlet = ""
        target = initial
        service = ServiceSelection.service(for: initial, in: services)
        scope = request.scope != nil ? "scope" : request.source ?? "all"
        reload()
        if let exit = request.draft?.exit {
            let token = model.global.ruleTarget(exit)
            original = exit == .direct ? ProxyMember.direct.id : catalog.first { $0.exit == exit }?.id ??
                token.map { id in model.proxies.groups.contains(where: { $0.id == id }) ? "group:" + id : id } ?? ""
        }
        if !request.selected.isEmpty {
            add(ordered(request.selected))
        } else if request.draft == nil {
            prepareCandidates()
        }
        if request.quick {
            let eligible = catalog.filter { !$0.reference && $0.exit != nil && $0.reason == nil }
            let ranked = eligible.map { (choice: $0, delay: delay($0.id) ?? Int.max) }
            add(ranked.sorted { $0.delay < $1.delay }.map(\.choice))
        }
        if initial.address.isEmpty || (request.quick && ServiceSelection.host(initial) == nil) { editingTarget = true }
    }

    @ObservationIgnored private var started = false

    func startQuickSelection() {
        guard request.quick, !started else { return }
        started = true
        requestRun(selected.map(\.id))
    }

    func reload() {
        var list = [SelectionChoice]()
        let sources = model.configurations
        let unavailable = selectionText("依赖缺失或无法独立构建")
        for source in sources {
            let nodes = source.nodes + source.subscriptionNodes.filter { source.node(id: $0.id) == nil }
            for node in nodes {
                let independent = source.node(id: node.id) != nil
                list.append(.init(member: .node(node), source: source.label, owner: source.key,
                                  exit: independent ? .node(source: source.id, name: node.name) : nil,
                                  dependencies: [source.id], reason: source.blocked ? unavailable : nil,
                                  tcpOnly: node.transport.lowercased() == "ssh"))
            }
        }
        let value = model.personal.value
        if let personal = model.personal.catalog {
            for id in value.outlets {
                guard let node = personal.byID[id] else { continue }
                let chain = value.chains.first { $0.id == id }
                let hops = (chain?.hops ?? [.personal(id)]).map(value.resolvedHop)
                var deps = Set<UUID>()
                var alias: String?
                var tcp = node.transport.lowercased() == "ssh"
                for hop in hops {
                    if case .node(let owner, let name) = hop {
                        deps.insert(owner)
                        let ref = sources.first { $0.id == owner }?.node(named: name)
                        if chain == nil { alias = ref?.id }
                        tcp = tcp || ref?.transport.lowercased() == "ssh"
                    } else if case .personal(let server) = hop {
                        tcp = tcp || personal.byID[server]?.transport.lowercased() == "ssh"
                    }
                }
                let reason = personal.missing.contains(id) ? unavailable :
                    (chain?.mode ?? .fixed) == .fixed && chain?.relay.groupID == nil ? nil : selectionText("动态路径可能改变选路，请选择固定成员")
                list.append(.init(member: .node(node), source: selectionText("我的代理"), owner: "personal", exit: .personal(id),
                                  alias: alias, dependencies: deps, reason: reason, tcpOnly: tcp))
            }
        }
        var seen = Set(list.map(\.id))
        for group in model.proxies.groups {
            for member in group.members where member.node != nil {
                guard let id = model.globalID(for: member), seen.insert(id).inserted else { continue }
                list.append(.init(member: member, source: member.node?.source ?? group.name, owner: "other",
                                  exit: nil, reason: model.local == nil ? nil : unavailable))
            }
            let member = ProxyMember.group(id: group.id, name: group.name)
            var exit: PersonalRule.Exit?
            var deps = Set<UUID>()
            if let uuid = UUID(uuidString: String(group.id.dropFirst("personal:".count))), group.id.hasPrefix("personal:") {
                exit = .personal(uuid)
            } else if let owner = model.current?.id {
                exit = .configurationGroup(source: owner, name: group.name)
                deps.insert(owner)
            }
            let loaded = model.local == nil || model.local?.outlets[member.id] != nil
            let reason = group.mode != .select ? selectionText("动态路径可能改变选路，请选择固定成员") :
                loaded ? nil : selectionText("策略组未加载")
            list.append(.init(member: member, source: group.mode.localizedTitle, owner: "groups", exit: exit, dependencies: deps, reason: reason))
        }
        catalog = list
        let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        selected = selected.map { old in
            if old.member == .direct { return old }
            if let updated = byID[old.id], updated.exit == old.exit { return updated }
            var missing = old
            missing.reason = unavailable
            return missing
        }
        invalidate()
    }

    func additions(_ choices: [SelectionChoice]) -> [SelectionChoice] {
        var keys = Set(selected.map(\.key))
        return choices.filter { $0.reason == nil && keys.insert($0.key).inserted }
    }

    func add(_ choices: [SelectionChoice]) {
        selected.append(contentsOf: additions(choices))
    }

    func toggle(_ choice: SelectionChoice) {
        if let i = selected.firstIndex(where: { $0.key == choice.key }) { selected.remove(at: i) }
        else { add([choice]) }
    }

    func normalDelay(_ id: String) -> Bool {
        let nodes = model.nodes
        if nodes.customMeasurements.contains(id) || nodes.skipped.contains(id) || nodes.connections[id] == .notRun { return false }
        if let server = model.personal.servers[id], server.preferences.mode != .global { return false }
        if let chain = nodes.chainResults[id], chain.address != nodes.globalTestAddress() { return false }
        return true
    }

    func delay(_ id: String) -> Int? { normalDelay(id) ? model.nodes.delays[id] : nil }

    func delayLabel(_ id: String) -> String {
        let nodes = model.nodes
        if nodes.skipped.contains(id) { return selectionText("入口") }
        if nodes.connections[id] == .notRun { return "—" }
        if nodes.tested.contains(id) && !normalDelay(id) { return selectionText("其他目标") }
        return nodes.delayText(id, untested: "—")
    }

    func setTarget(_ new: ServiceTarget, service: String?) {
        var item = new
        guard !running else { return }
        if request.draft == nil { original = new.outlet }
        item.outlet = ""
        if target.address != item.address || target.method != item.method || target.expected != item.expected ||
            target.timeout != item.timeout || target.follow != item.follow {
            rows = []
            selection = []
            showingResults = false
        }
        let retarget = target.address != item.address || self.service != service
        target = item
        self.service = service
        if retarget && automatic && !explicitScope {
            prepareCandidates()
        }
    }

    func requestRun(_ ids: [String], confirmed: Bool = false) {
        guard !closed, !running, ready, !ids.isEmpty, ServiceSelection.host(target) != nil else { return }
        if ids.count > 20 && !confirmed { confirmation = ids; return }
        invalidate()
        let wanted = Set(ids)
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        batchConcurrency = concurrency
        batch = UUID()
        basis = SelectionBasis(session: model.local?.status?.session, network: model.local?.networkRevision,
                               version: revision, revisions: sourceRevisions,
                               versions: Dictionary(uniqueKeysWithValues: model.configurations.map { ($0.id, $0.version) }),
                               library: model.personal.value.revision)
        rows = items.map { item in
            if !wanted.contains(item.id), let row = previous[item.id] { return row }
            if let reason = item.reason { return SelectionRow(choice: item, state: .skipped, issue: reason) }
            guard wanted.contains(item.id) else { return SelectionRow(choice: item) }
            return SelectionRow(choice: item, batch: batch)
        }
        queue = rows.filter { wanted.contains($0.id) && $0.state == .waiting }.map(\.id)[...]
        if let suggestedID, selection == [suggestedID] { selection = [] }
        suggestedID = nil
        selection.formIntersection(rows.map(\.id))
        message = nil
        showingResults = true
        stopping = false
        running = true
        if request.memberTest, model.local != nil, basis.version == nil, !queue.isEmpty {
            // Share one listener-free measurement core across all fixed members.
            let nodes = rows.compactMap { $0.batch == batch ? $0.choice.member.node : nil }
            standalone = Task { [model] in
                try Task.checkCancellation()
                guard let prepare = model.nodes.prepare, model.local?.status == nil else { throw RuntimeFailure.unavailable }
                return try await prepare(nodes, nil)
            }
        } else if let local = model.local, let version = basis.version, !queue.isEmpty {
            let fixedIDs = Set(rows.compactMap { row in
                wanted.contains(row.id) && row.state == .waiting && !row.choice.reference ? row.id : nil
            })
            preparation = Task { [target] in
                try Task.checkCancellation()
                let input = fixedIDs.isEmpty ? nil : try await local.measurementInput(fixedIDs, usingTUN: local.usingTUN)
                try Task.checkCancellation()
                return try await local.engine.prepareComparison(target, input: input, revision: version)
            }
        }
        pump()
    }

    func resumeAfterApply() {
        guard running && !closed else { return }
        invalidate()
        pump()
    }

    private func pump() {
        // No-op applications may briefly suspend verification without
        // replacing the live graph. Keep undispatched items in order.
        if !stopping && !queue.isEmpty && model.local?.applying == true { return }
        while !stopping && active.count < batchConcurrency, let id = queue.popFirst() {
            guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].state == .waiting else { continue }
            rows[index].state = .preparing
            active[id] = Task { await execute(index, token: batch) }
        }
        if active.isEmpty {
            finishBatch()
            if selection.isEmpty, let fastest {
                suggestedID = fastest.id
                selection = [fastest.id]
            }
        }
    }

    private func finishBatch() {
        preparation = nil
        if let task = standalone {
            standalone = nil
            Task { await (try? task.value)?.close() }
        }
        running = false
        stopping = false
    }

    private func execute(_ index: Int, token: UUID) async {
        let choice = rows[index].choice
        let id = choice.id
        let generation = model.generation
        defer {
            active[id] = nil
            if !closed { pump() }
            else if active.isEmpty { finishBatch() }
        }
        do {
            try Task.checkCancellation()
            guard valid(choice) else { rows[index].state = .stale; return }
            let answer: ServiceComparison
            if let standalone {
                let measurement = try await standalone.value
                try Task.checkCancellation()
                guard valid(choice), !choice.reference, let check = measurement.service else { throw RuntimeFailure.unavailable }
                rows[index].state = .testing
                answer = ServiceComparison(try await check(id, target), hops: [])
            } else if let local = model.local {
                guard let version = basis.version, let preparation else { throw CancellationError() }
                let path: ServicePath
                if id.isEmpty { path = .current }
                else if choice.member == .direct { path = .direct }
                else if choice.reference { path = .group(id) }
                else { path = .fixed(id) }
                let probe: ServiceProbe
                do { probe = try await preparation.value }
                catch {
                    // A broken dependency must not prevent independent paths or references.
                    try Task.checkCancellation()
                    guard valid(choice), version == local.verifiedRevision else { throw CancellationError() }
                    let input: RuntimeConfiguration?
                    if case .fixed = path { input = try await local.measurementInput([id], usingTUN: local.usingTUN) }
                    else { input = nil }
                    probe = try await local.engine.prepareComparison(target, input: input, revision: version)
                }
                try Task.checkCancellation()
                guard valid(choice), version == local.verifiedRevision else { throw CancellationError() }
                rows[index].state = .testing
                answer = try await probe(path)
            } else {
                rows[index].state = .testing
                answer = try await preview(index)
            }
            try Task.checkCancellation()
            guard batch == token, valid(choice) else { rows[index].state = .stale; return }
            rows[index].state = answer.result == nil ? .skipped : .completed
            rows[index].report = answer
            rows[index].date = .now
            rows[index].evidence = answer.hops.map { hop in
                hop.identities.reversed().map { identity in
                    if identity == ProxyMember.direct.id { return String(localized: "直连") }
                    if let item = catalog.first(where: { $0.id == identity }) {
                        return item.name + " · " + item.source
                    }
                    return model.local?.outlets[identity] ?? selectionText("未能确认")
                }.joined(separator: " → ")
            }
        } catch {
            if rows[index].state == .stale { return }
            if !valid(choice) { rows[index].state = .stale }
            else if Task.isCancelled { rows[index].state = .cancelled }
            else if standalone != nil {
                let reason = (error as? CompilationDiagnostic)?.message ?? (error as? RuntimeFailure)?.localizedDescription
                    ?? selectionText("来源、依赖或运行环境已变化，请重新检测。")
                if rows[index].state == .preparing { message = reason }
                rows[index].issue = reason
                rows[index].state = .skipped
            }
            else if rows[index].state == .preparing,
                    model.local?.applying == true || (generation != model.generation && ready) {
                // Only requeue work that has never called the probe. A changed
                // session, graph or source is checked again before dispatch.
                rows[index].state = .waiting
                queue = rows.filter { $0.batch == token && $0.state == .waiting }.map(\.id)[...]
            } else {
                rows[index].issue = rows[index].state == .preparing && ready ? selectionText("依赖缺失或无法独立构建") : selectionText("检测中断")
                rows[index].state = .skipped
            }
        }
    }

    private func preview(_ index: Int) async throws -> ServiceComparison {
        try await Task.sleep(for: .milliseconds(600 + index % 3 * 300))
        let reference = rows[index].choice.reference
        let code = reference ? 200 : [200, 200, 0, 403, 200, 429][index % 6]
        let ms = reference ? 1280 : [1280, 320, target.timeout * 1000, 280, 680, 410][index % 6]
        let state = code == 0 ? ServiceResult.State.timeout : ServiceResult.classify(code: code, expected: target.expected)
        let samples = [ServiceSample(failed: code == 0, steps: [.init(.prepare, 12), .init(.tcp, 35),
            .init(.tunnel, 85), .init(code == 0 ? .tlsReply : .headers, ms - 132)])]
        let ids = reference && rows[index].choice.member != .direct ? [currentID].compactMap { $0 } : [rows[index].id]
        return .init(ServiceResult(state, milliseconds: ms, code: code, samples: samples),
                     hops: [.init(code: code, identities: code == 0 ? [] : ids)])
    }

    func valid(_ item: SelectionChoice) -> Bool {
        !closed && basis.matches(item, in: model)
    }

    func adoption(_ item: SelectionChoice) -> SelectionExit? {
        guard let exit = item.exit, ready, valid(item) else { return nil }
        return SelectionExit(exit: exit) { [weak model, basis] in
            guard let model, basis.matches(item, in: model),
                  model.personal.sources?.busy.isDisjoint(with: item.dependencies) != false else { return false }
            return model.local == nil || (model.canCheck && !model.waitingForNetwork &&
                                          model.local?.verifiedRevision == basis.version)
        }
    }

    func invalidate() {
        for index in rows.indices where !valid(rows[index].choice) {
            rows[index].state = .stale
            active[rows[index].id]?.cancel()
        }
        if running && rows.allSatisfy({ $0.state == .stale }) { stop() }
    }

    func stop(close: Bool = false) {
        if close { closed = true }
        stopping = true
        queue = []
        preparation?.cancel()
        standalone?.cancel()
        for task in active.values { task.cancel() }
        if active.isEmpty { finishBatch() }
    }
}
