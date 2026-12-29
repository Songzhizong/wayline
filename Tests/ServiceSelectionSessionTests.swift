
private extension MenuSessionTests {
    static func selectionChecks() async throws {
        try await selectionSourceChecks()
        var environment = AppEnvironment.preview
        environment.previewLibrary = {
            var library = PersonalLibrary()
            for i in 1...48 {
                library.servers.append(.init(yaml: "{name: 示例节点 \(i), type: socks5, server: 192.0.2.12, port: \(9000+i)}"))
            }
            let services = try PersonalFiles.bundledServices()
            var group = PersonalRule()
            group.name = "示例规则组"
            group.members = []
            group.exit = .direct
            try group.appendServices(["claude", "openai"], from: services)
            return try library.binding(services).replacingRules([group])
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("selection catalog") { model.personal.catalog != nil }
        let target = ServiceTarget.presets.first { $0.name == "Claude" }!
        let run = SelectionSession(model, .init(target: target))
        let choices = run.catalog.filter { $0.owner == "personal" }
        let delays = model.nodes.delays
        let before = model.personal.value.ruleSet.revision
        guard let group = model.personal.value.editableRules.first(where: { $0.isGroup && $0.members.count == 2 }),
              let member = model.personal.value.editableRules.rule(id: group.members[0].id) else {
            throw Failure("selection sample group")
        }
        guard run.service == "claude", !run.running, run.items.isEmpty, choices.count == 48 else {
            throw Failure("selection initial scope")
        }
        let quick = SelectionSession(model, .init(draft: group, quick: true))
        quick.startQuickSelection()
        guard quick.target.address == target.address, !quick.editingTarget,
              quick.confirmation?.count == quick.selected.count, quick.selected.count >= choices.count,
              quick.selected.allSatisfy({ !$0.reference && $0.exit != nil && $0.reason == nil }),
              !quick.running else { throw Failure("quick selection defaults") }
        quick.confirmation = nil
        guard let general = quick.generalTarget else { throw Failure("missing general target") }
        quick.setTarget(general, service: nil)
        quick.startQuickSelection()
        guard quick.confirmation == nil, quick.target.address == model.settings.settings.kernel.speedTest.effectiveURL,
              SelectionSession(model, .init(draft: group, quick: true)).target.address == target.address else {
            throw Failure("temporary selection target")
        }
        let fallback = SelectionSession(model, .init(draft: PersonalRule(), quick: true))
        fallback.selected = Array(choices.prefix(4))
        fallback.startQuickSelection()
        guard fallback.running, fallback.target.address == quick.target.address else { throw Failure("quick selection start") }
        try await waitFor("quick selection live result") { fallback.bestSoFar != nil }
        guard fallback.running, let best = fallback.bestSoFar, let early = fallback.adoption(best.choice) else {
            throw Failure("quick selection early adoption")
        }
        fallback.stop(close: true)
        try await waitFor("quick selection early stop") { !fallback.running }
        guard early.isCurrent() else { throw Failure("quick selection invalid after closing") }
        model.settings.update { $0.kernel.speedTest.concurrency = 7 }
        let custom = SelectionSession(model, .init(target: target))
        custom.add(choices)
        custom.requestRun(custom.items.map(\.id), confirmed: true)
        guard custom.rows.count(where: { $0.state == .preparing }) == 7,
              custom.estimatedTimeoutSeconds(for: 48) == 7 * target.timeout else { throw Failure("custom concurrency") }
        custom.stop(close: true)
        try await waitFor("custom selection stop") { !custom.running }
        model.settings.update { $0.kernel.speedTest.concurrency = 32 }
        run.add(choices)
        run.add(choices)
        run.requestRun(run.items.map(\.id))
        guard run.confirmation?.count == 48,
              run.estimatedTimeoutSeconds(for: 48) == 2 * target.timeout,
              run.estimatedTimeoutSeconds(for: 32) == target.timeout,
              !run.running, run.rows.isEmpty else { throw Failure("selection cost") }
        run.confirmation = nil
        run.current = true
        run.requestRun(run.items.map(\.id), confirmed: true)
        guard run.rows.filter({ $0.state == .preparing }).count == 32,
              run.rows.filter(\.pending).count == 17 else { throw Failure("selection concurrency") }
        try await waitFor("selection first response") { run.rows.first?.matches == true }
        run.stop()
        try await waitFor("selection stop") { !run.running }
        guard run.rows.first?.matches == true, run.rows.last?.state == .waiting,
              run.rows.contains(where: { $0.state == .cancelled }) else { throw Failure("selection cancellation") }
        let first = run.rows[0].batch
        run.requestRun(run.rows.filter(\.pending).map(\.id), confirmed: true)
        try await waitFor("selection resume") { !run.running }
        guard run.rows.first?.batch == first, run.mixed, run.fastest == nil else { throw Failure("selection mixed times") }
        run.requestRun(run.items.map(\.id), confirmed: true)
        try await waitFor("selection all") { !run.running }
        guard !run.mixed, run.fastest?.result?.milliseconds == 320, run.fixed.count == 48,
              run.rows.last?.result?.milliseconds == 1280, model.nodes.delays == delays,
              model.personal.value.ruleSet.revision == before else { throw Failure("selection ranking or isolation") }

        var mismatch = run.fixed[0]
        mismatch.report = .init(ServiceResult(.forbidden, milliseconds: 100, code: 403), hops: [])
        var stale = mismatch
        stale.state = .stale
        let sample = [run.fastest!, mismatch, stale, SelectionRow(choice: choices[0]),
                      SelectionRow(choice: choices[1], state: .cancelled),
                      SelectionRow(choice: choices[2], state: .skipped)]
        let noResult = sample.filter(SelectionResultFilter.noResult.includes)
        guard SelectionResultFilter.allCases.map({ sample.count(where: $0.includes) }) == [6, 1, 1, 4],
              noResult.map(\.state) == [.stale, .waiting, .cancelled, .skipped],
              sample.filter(\.pending).map(\.state) == [.waiting, .cancelled] else {
            throw Failure("selection result filters")
        }
        mismatch.choice = SelectionChoice(member: .node(.init(id: "sample", name: "=1+1\tA\nB", region: "", source: "", transport: "")), source: "", owner: "", exit: nil)
        let lines = SelectionRow.table([mismatch, stale]).components(separatedBy: "\n")
        guard lines.count == 3, lines[1] == "'=1+1 A B\t403\t100 ms\t" + mismatch.status,
              lines[2].hasSuffix("\t—\t—\t" + stale.status) else { throw Failure("selection table copy") }
        let partial = SelectionSession(model, .init(target: target))
        partial.add(Array(choices.prefix(3)))
        partial.current = true
        partial.requestRun(partial.items.map(\.id))
        partial.stop()
        try await waitFor("cancel before first result") { !partial.running }
        partial.requestRun([choices[0].id])
        guard partial.round.count == 1 else { throw Failure("partial progress includes prior batch") }
        try await waitFor("partial retest") { !partial.running }
        guard partial.fastest?.id == choices[0].id, !partial.mixed else { throw Failure("mixed cancelled results") }
        partial.requestRun([choices[1].id, ""])
        guard partial.round.count == 1 else { throw Failure("partial progress includes reference") }
        try await waitFor("mixed retest") { !partial.running }
        guard partial.mixed, partial.fastest == nil else { throw Failure("missing mixed results") }
        partial.selection = [""]
        let actual = choices[0].id
        let response = ServiceResult(.normal, milliseconds: 100, code: 200)
        partial.rows[3].report = .init(response, hops: [.init(code: 302, identities: [actual]), .init(code: 200, identities: [actual])])
        guard partial.actualNode?.id == actual else { throw Failure("current reference did not resolve to fixed node") }
        partial.rows[3].report = .init(response, hops: [.init(code: 302, identities: [actual]), .init(code: 200, identities: [choices[1].id])])
        guard partial.actualNode == nil else { throw Failure("divergent reference mapped to a fixed node") }
        guard let candidate = run.catalog.first(where: { !$0.reference && !run.groups(for: $0).isEmpty }),
              let eligible = run.groups(for: candidate).first else { throw Failure("no switchable preview member") }
        guard !SelectionSession(model, .init(group: "missing")).canSwitchOrigin(to: candidate),
              SelectionSession(model, .init(group: eligible.id)).canSwitchOrigin(to: candidate)
        else { throw Failure("selection switched an unrelated group") }

        var draft = member
        guard let selection = run.adoption(choices[1]) else { throw Failure("selection unavailable for draft") }
        draft.exit = selection.exit
        let request = RuleSheet(rule: draft, revision: before, detachFrom: group.id, checkSelection: selection.isCurrent)
        var rows = model.personal.value.editableRules
        try request.store(draft, in: &rows)
        guard rows.rule(id: member.id) == draft, rows.parent(of: member.id) == nil,
              rows.rule(id: group.members[1].id)?.exit == .direct,
              model.personal.value.editableRules.parent(of: member.id)?.id == group.id else {
            throw Failure("selection atomic draft")
        }
        var changed = target
        changed.method = "HEAD"
        run.setTarget(changed, service: nil)
        guard run.rows.isEmpty, run.selected.count == 48, !run.showingResults else { throw Failure("selection changed request") }
        run.requestRun(run.items.map(\.id), confirmed: true)
        run.stop(close: true)
        try await waitFor("selection close") { !run.running }
        guard !run.valid(choices[1]), !run.rows.contains(where: { $0.result != nil }) else {
            throw Failure("selection stale result")
        }
        rows = model.personal.value.editableRules
        try request.store(draft, in: &rows)
        try await model.personal.saveRules(rows, revision: before)
        guard model.personal.value.editableRules.rule(id: member.id)?.exit == draft.exit,
              model.personal.value.editableRules.rule(id: group.members[1].id)?.exit == .direct else {
            throw Failure("selection saved scope")
        }
        print("PASS service selection queue, cancellation, retest, stale rejection and atomic detach")
    }

    static func selectionSourceChecks() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SubscriptionFiles(data: root, subscriptions: root)
        let seed = SubscriptionStore(repository: files)
        func fixture(_ port: Int) throws -> URL {
            let file = root.appending(path: "Example-\(port).yaml")
            try Data("proxies: [{name: Sample, type: http, server: 127.0.0.1, port: \(port)}]".utf8).write(to: file)
            return file
        }
        await seed.importFiles([try fixture(8401), try fixture(8402)])
        guard seed.items.count == 2 else { throw Failure("selection sources") }
        let a = seed.items[0], b = seed.items[1]
        var environment = AppEnvironment.preview
        environment.repository = files
        environment.previewLibrary = {
            var library = PersonalLibrary()
            library.links = [.init(source: a.id, original: "Sample", name: "Alias")]
            library.chains = [.init(name: "Chain", relay: .node(a.id, "Sample"), exit: .node(b.id, "Sample"))]
            return library
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("selection catalogs") {
            model.configurations.count == 2 && model.personal.catalog?.chains.count == 1 &&
                model.personal.catalog?.missing.isEmpty == true
        }
        var draft = PersonalRule()
        draft.exit = .node(source: a.id, name: "Sample")
        let run = SelectionSession(model, .init(draft: draft))
        guard let one = run.catalog.first(where: { $0.exit == draft.exit }),
              let two = run.catalog.first(where: { $0.owner != "personal" && $0.dependencies == [b.id] }),
              let alias = run.catalog.first(where: { $0.owner == "personal" && $0.dependencies == [a.id] }),
              let chain = run.catalog.first(where: { $0.dependencies == [a.id, b.id] })
        else { throw Failure("selection source choices") }
        run.setTarget(ServiceTarget.presets[0], service: nil)
        run.add([one, alias, two, chain])
        guard run.original == one.id, run.items.map(\.id) == [one.id, two.id, chain.id],
              run.additions([alias, two]).isEmpty else { throw Failure("selection aliases or original") }
        run.requestRun(run.items.map(\.id))
        try await waitFor("selection cross-source results") { !run.running }
        guard let first = run.adoption(one), let second = run.adoption(two), let route = run.adoption(chain)
        else { throw Failure("selection missing adoption") }
        run.stop(close: true)
        guard first.isCurrent(), second.isCurrent(), route.isCurrent() else { throw Failure("closing invalidated draft") }
        let store = session.subscriptions
        let update = try await store.preview(.file(fixture(8403)), for: b)
        let active = SelectionSession(model, .init(target: run.target))
        active.add([one, two, chain])
        active.requestRun(active.items.map(\.id))
        try await waitFor("comparison started") { active.rows.allSatisfy { $0.state == .testing } }
        try await store.confirm(update)
        active.invalidate()
        try await waitFor("remaining comparison") { !active.running }
        guard active.rows.first?.matches == true, active.rows.dropFirst().allSatisfy({ $0.state == .stale }) else {
            throw Failure("source replacement affected the wrong rows")
        }
        guard first.isCurrent(), !second.isCurrent(), !route.isCurrent() else { throw Failure("same-name replacement") }
        draft.exit = second.exit
        var request = RuleSheet(rule: draft, revision: model.personal.value.ruleSet.revision, checkSelection: second.isCurrent)
        var rows = [PersonalRule]()
        do {
            try request.store(draft, in: &rows)
            throw Failure("stale comparison was saved")
        } catch SourceIssue.stale {}
        request.checkSelection = first.isCurrent
        draft.exit = first.exit
        try request.store(draft, in: &rows)
        guard rows.first?.exit == first.exit else { throw Failure("fresh comparison was blocked") }
        print("PASS source aliases, original exit, independent draft receipt and same-name replacement")
    }
}

private extension MenuSessionTests {
    static func selectionPreparation(_ model: OverviewModel, runtime: BurstRuntime,
                                     chain: ProxyNode, extra: ProxyNode) async throws {
        guard let local = model.local else { throw Failure("no selection runtime") }
        let routes = DNSChannel.snapshot()
        let delays = model.nodes.delays
        let revision = local.verifiedRevision
        var target = ServiceTarget("Sample", "http://127.0.0.1:34567/chain-test")
        target.method = "HEAD"
        let run = SelectionSession(model, .init(target: target, selected: [chain.id, extra.id]))
        guard run.ready, run.items.count == 2 else { throw Failure("selection unavailable") }
        runtime.boundary = .comparison
        run.requestRun(run.items.map(\.id))
        try await waitFor("selection preparation") { runtime.release != nil }
        local.setTestApplying(true)
        runtime.resume()
        try await waitFor("selection suspended during reverification") { run.rows.allSatisfy { $0.state == .waiting } }
        local.setTestApplying(false)
        run.resumeAfterApply()
        try await waitFor("selection reverified") { !run.running }
        guard run.rows.map({ $0.result?.code }) == [200, 204], model.nodes.delays == delays,
              DNSChannel.snapshot() == routes, local.verifiedRevision == revision else {
            throw Failure("reverification lost pending work or changed runtime data")
        }
        runtime.boundary = .comparison
        run.requestRun(run.items.map(\.id))
        try await waitFor("selection close in preparation") { runtime.release != nil }
        run.stop(close: true)
        runtime.resume()
        try await waitFor("selection drained") { !run.running }
        guard run.rows.allSatisfy({ $0.result == nil && !$0.matches }), DNSChannel.snapshot() == routes else {
            throw Failure("late result after close")
        }
    }
}
