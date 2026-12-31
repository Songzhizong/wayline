
private extension MenuSessionTests {
    static func memberTargetIcons() throws {
        let targets = Array(ServiceTarget.presets.prefix(5))
        for scheme in [ColorScheme.light, .dark] {
            let menu = MemberTargetMenu(targets: targets, current: targets[0], start: { _ in }, more: {}).makeMenu(scheme: scheme)
            for target in targets {
                guard let item = menu.item(withTitle: target.name), let image = item.image,
                      max(image.size.width, image.size.height) == 16,
                      item.state == (target == targets[0] ? .on : .off) else { throw Failure("service menu icon or selection") }
            }
        }
        print("PASS service target menu icons and checkmarks")
    }

    static func selectionChecks() async throws {
        try memberTargetIcons()
        try await selectionSourceChecks()
        var environment = AppEnvironment.preview
        environment.makePowerSession = { PowerSession(started: .now) {} }
        environment.previewLibrary = {
            var library = PersonalLibrary()
            for i in 1...48 {
                library.servers.append(.init(yaml: "{name: 示例节点 \(i), type: socks5, server: 192.0.2.12, port: \(9000+i)}"))
            }
            library.groups = [.init(yaml: "{name: Sample, type: select, proxies: [DIRECT, REJECT]}")]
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
        guard run.service == "claude", !run.running, run.automatic, run.items.count == 5, choices.count == 48 else {
            throw Failure("selection initial scope")
        }
        let grid = MemberServiceTest(model: model, target: target, filter: .init())
        guard !grid.measure([.direct, .reject]), grid.measure(choices.prefix(21).map(\.member)),
              grid.run.round.count == 21, grid.run.confirmation == nil else { throw Failure("grid service scope") }
        try await waitFor("grid service results") { !grid.run.running }
        grid.status = .unmatched
        guard grid.responseTimes[choices[1].id] == 320, grid.responseTimes[choices[3].id] == nil,
              grid.matchingIDs?.contains(choices[3].id) == true, grid.row(choices[3].id)?.result?.code == 403,
              let preserved = grid.row(choices[0].id)?.batch, grid.measure([choices[3].member]),
              grid.run.round.count == 1 else { throw Failure("grid service filter or retry") }
        grid.run.stop()
        try await waitFor("grid service cancellation") { !grid.run.running }
        guard grid.row(choices[0].id)?.batch == preserved, model.nodes.delays == delays,
              model.personal.value.ruleSet.revision == before else { throw Failure("grid service isolation") }
        print("PASS proxy service scope, response ranking, filtering, retry and cancellation")
        let empty = SelectionSession(model, .init(target: target))
        empty.catalog = []
        empty.prepareCandidates()
        empty.reload()
        empty.setTarget(ServiceTarget.presets[0], service: nil)
        guard empty.selected.count == 5 else { throw Failure("selection empty scope blocked retarget") }
        let manual = SelectionSession(model, .init(target: target))
        manual.toggle(manual.selected[0])
        let retained = manual.selected.map(\.id)
        manual.setTarget(ServiceTarget.presets[0], service: nil)
        guard !manual.automatic, retained.count == 4, manual.selected.map(\.id) == retained else {
            throw Failure("selection replaced manual choices")
        }
        let explicit = SelectionSession(model, .init(target: target, scope: []))
        explicit.setTarget(ServiceTarget.presets[0], service: nil)
        guard explicit.selected.isEmpty else { throw Failure("selection widened explicit empty scope") }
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
        guard run.rows.first?.batch == first, run.round.contains(where: { $0.batch != first }), run.fastest != nil else { throw Failure("selection mixed times") }
        run.requestRun(run.items.map(\.id), confirmed: true)
        try await waitFor("selection all") { !run.running }
        guard run.round.count == 48, run.fastest?.result?.milliseconds == 320, run.fixed.count == 48,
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
        let partial = SelectionSession(model, .init(target: target, selected: choices.prefix(3).map(\.id)))
        partial.current = true
        partial.requestRun(partial.items.map(\.id))
        partial.stop()
        try await waitFor("cancel before first result") { !partial.running }
        partial.requestRun([choices[0].id])
        guard partial.round.count == 1 else { throw Failure("partial progress includes prior batch") }
        try await waitFor("partial retest") { !partial.running }
        guard partial.fastest?.id == choices[0].id, partial.fixed.compactMap(\.result).count == 1 else { throw Failure("mixed cancelled results") }
        partial.requestRun([choices[1].id, ""])
        guard partial.round.count == 1 else { throw Failure("partial progress includes reference") }
        try await waitFor("mixed retest") { !partial.running }
        guard partial.rows[0].batch != partial.rows[1].batch, partial.fastest?.id == choices[1].id else { throw Failure("missing mixed results") }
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
        draft.hasCustomExit = true
        let request = RuleSheet(rule: draft, revision: before, parent: group, checkSelection: selection.isCurrent)
        var rows = model.personal.value.editableRules
        try request.store(draft, in: &rows)
        guard rows.rule(id: member.id) == draft, rows.parent(of: member.id)?.id == group.id,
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
        var disabled = group
        disabled.enabled = false
        try await model.personal.saveRules([disabled], revision: model.personal.value.ruleSet.revision)
        let chat = ServiceTarget.presets.first { $0.name == "ChatGPT" }!
        model.checks.previewRestrictedService(chat)
        guard model.checks.lastFailures(in: [chat]) == [chat],
              model.checks.results[chat.id]?.selectionStatus == selectionText("访问受限") else {
            throw Failure("selection restricted service")
        }
        _ = try await model.nodes.measure(choices.prefix(12).compactMap(\.member.node), concurrency: 12)
        let comparison = SelectionSession(model, .init(target: chat))
        let fastestDelays = choices.compactMap { comparison.delay($0.id) }.sorted().prefix(5)
        guard fastestDelays.count == 5, comparison.selected.compactMap({ comparison.delay($0.id) }) == Array(fastestDelays)
        else { throw Failure("selection must prefer ordinary latency") }
        let pool = choices.prefix(12).sorted { (comparison.delay($0.id) ?? .max) < (comparison.delay($1.id) ?? .max) }
        let regional = pool.enumerated().map { index, choice in
            let flag = index < 5 ? "🇯🇵" : index == 5 ? "🇸🇬" : "🇺🇸"
            return SelectionChoice(member: .node(.init(id: choice.id, name: flag + " Sample", region: "", source: "", transport: "")),
                                   source: choice.source, owner: choice.owner, exit: choice.exit)
        }
        let retry = SelectionSession(model, .init(target: chat, scope: []))
        guard retry.suggestions(from: regional, more: false).map(\.id) == pool.prefix(5).map(\.id),
              retry.suggestions(from: regional, more: true).map(\.id) == [0, 5, 6, 1, 2].map({ pool[$0].id })
        else { throw Failure("selection latency first and region diversity on retry") }
        var measuredAlias = pool[0]
        measuredAlias.alias = choices[20].id
        let aliasPool = [choices[20], measuredAlias] + Array(pool.dropFirst())
        guard retry.suggestions(from: aliasPool, more: false).first?.id == measuredAlias.id,
              retry.rankedByDelay(aliasPool).first?.id == measuredAlias.id else {
            throw Failure("selection discarded measured alias")
        }
        comparison.current = true
        comparison.requestRun(comparison.items.map(\.id))
        try await waitFor("selection first five") { !comparison.running }
        guard let best = comparison.fastest, comparison.chosen?.id == best.id,
              let change = comparison.simpleChange(best.choice), change.parent?.id == group.id else {
            throw Failure("selection default recommendation or group action")
        }
        try await selectionPreview(comparison, change)
        var otherExpectation = chat
        otherExpectation.expected = 204
        let failed = SelectionSession(model, .init(target: otherExpectation))
        failed.current = true
        failed.requestRun(failed.items.map(\.id))
        try await waitFor("selection no matches") { !failed.running }
        guard failed.fastest == nil, failed.selection.isEmpty, failed.nextChoices.count == 5,
              failed.fixed.count == 5, failed.rows.count == 6 else { throw Failure("selection no matches") }
        failed.requestRun([""])
        try await waitFor("selection reference only") { !failed.running }
        guard failed.round.isEmpty, failed.nextChoices.count == 5 else {
            throw Failure("selection lost next batch after reference retest")
        }
        failed.appendNext()
        try await waitFor("selection more failures") { !failed.running }
        failed.requestRun([failed.fixed[5].id])
        try await waitFor("selection rate limited") { !failed.running }
        guard failed.round.first?.result?.code == 429, failed.nextChoices.isEmpty else {
            throw Failure("selection ignored latest rate limit")
        }
        failed.requestRun([""])
        try await waitFor("selection reference after rate limit") { !failed.running }
        guard failed.nextChoices.isEmpty else { throw Failure("selection cleared rate limit on reference retest") }
        let firstIDs = comparison.fixed.map(\.id)
        comparison.selection = [firstIDs[0]]
        comparison.appendNext()
        try await waitFor("selection next five") { !comparison.running }
        guard comparison.fixed.count == 10, Set(comparison.fixed.map(\.id)).count == 10,
              comparison.fixed.prefix(5).map(\.id) == firstIDs, comparison.fastest?.id == best.id,
              comparison.chosen?.id == firstIDs[0] else { throw Failure("selection append or manual selection") }
        comparison.selection = [best.id]
        await comparison.apply(change, to: best.choice)
        let stored = model.personal.value.editableRules
        guard comparison.saved == change.rule.id, stored.parent(of: change.rule.id)?.id == group.id,
              stored.rule(id: change.rule.id)?.hasCustomExit == true, stored.rule(id: change.rule.id)?.exit == best.choice.exit,
              let remaining = stored.first(where: { $0.id == group.id }), !remaining.enabled,
              remaining.members.map(\.enabled) == group.members.map(\.enabled),
              remaining.followingMembers == [group.members[0]] else { throw Failure("selection preserved disabled group") }
        let update = SelectionSession(model, .init(target: chat))
        update.requestRun(update.items.map(\.id))
        try await waitFor("selection standalone") { !update.running }
        guard let item = update.chosen?.choice, let edit = update.simpleChange(item),
              edit.parent?.id == group.id, edit.rule.id == change.rule.id else { throw Failure("selection standalone action") }
        let customTarget = ServiceTarget("Sample", "https://login.example.org/")
        let create = SelectionSession(model, .init(target: customTarget))
        create.requestRun(create.items.map(\.id))
        try await waitFor("selection new host") { !create.running }
        guard let hostItem = create.chosen?.choice, let host = create.simpleChange(hostItem),
              host.rule.addresses == ["login.example.org"], host.parent == nil else { throw Failure("selection host scope") }
        await create.apply(host, to: hostItem)
        guard create.saved == host.rule.id, model.personal.value.editableRules.rule(id: change.rule.id)?.exit == best.choice.exit
        else { throw Failure("selection host save") }
        var constrained = host.rule
        constrained.transport = .tcp
        try await model.personal.saveRules([constrained], revision: model.personal.value.ruleSet.revision)
        let complex = SelectionSession(model, .init(target: customTarget))
        complex.requestRun(complex.items.map(\.id))
        try await waitFor("selection constrained host") { !complex.running }
        guard let constrainedItem = complex.chosen?.choice, complex.simpleChange(constrainedItem) == nil else {
            throw Failure("selection must not replace a constrained rule directly")
        }
        try await selectionBoundaryChecks(model, chat, group, choices)
        print("PASS service selection queue, cancellation, retest, stale rejection and member overrides")
    }

    static func selectionBoundaryChecks(_ model: OverviewModel, _ chat: ServiceTarget,
                                        _ group: PersonalRule, _ choices: [SelectionChoice]) async throws {
        let quick = SelectionSession(model, .init(target: chat, draft: group, quick: true, fill: { _ in }))
        quick.selected = Array(choices.prefix(4)) + [.direct]
        quick.requestRun(quick.items.map(\.id))
        try await waitFor("selection quick boundaries") { !quick.running }
        quick.rows[4].report = .init(ServiceResult(.normal, milliseconds: 1, code: 200), hops: [])
        guard quick.fixed.count == 4, quick.fastest?.id == choices[1].id,
              quick.applicableChoice?.id == choices[1].id else { throw Failure("selection recommended direct") }
        for i in [2, 3] {
            quick.selection = [choices[i].id]
            guard quick.applicableChoice == nil else { throw Failure("selection offered failed quick adoption") }
        }
        guard let groupID = model.personal.value.groups.first?.id else { throw Failure("selection group fixture") }
        var linked = group
        linked.exit = .personal(groupID)
        try await model.personal.saveRules([linked], revision: model.personal.value.ruleSet.revision)
        let fallback = SelectionSession(model, .init(target: chat))
        let key = PersonalLibrary.key(groupID)
        let explicit = SelectionSession(model, .init(target: chat, group: key))
        guard explicit.group?.id == key, explicit.selected.isEmpty, fallback.scope == "personal",
              fallback.selected.count == 5 else { throw Failure("selection group fallback or explicit group boundary") }
        var ai = group
        ai.enabled = true
        ai.members[1].enabled = false
        try ai.appendServices(["google-ai"], from: model.personal.value.services)
        var api = PersonalRule()
        api.name = "API"
        api.addresses = ["api.openai.com"]
        api.exit = .direct
        try await model.personal.saveRules([ai, api], revision: model.personal.value.ruleSet.revision)
        let before = model.personal.value.ruleSet.revision
        let conflict = SelectionSession(model, .init(target: chat))
        conflict.requestRun(conflict.items.map(\.id))
        try await waitFor("selection overlap check") { !conflict.running }
        guard let item = conflict.applicableChoice, let change = conflict.simpleChange(item) else {
            throw Failure("selection overlap proposal")
        }
        await conflict.apply(change, to: item)
        guard conflict.applying?.id == item.id, conflict.message?.contains(api.name) == true, conflict.saved == nil,
              model.personal.value.ruleSet.revision == before else { throw Failure("selection shadowed later API rule") }

        ai.members[1].enabled = true
        try await model.personal.saveRules([ai], revision: before)
        var pinned = chat
        pinned.outlet = choices[0].id
        guard model.saveTargets([pinned]) else { throw Failure("selection monitor fixture") }
        let active = SelectionSession(model, .init(target: pinned))
        active.requestRun(active.items.map(\.id))
        try await waitFor("selection active group") { !active.running }
        guard let winner = active.applicableChoice, let override = active.simpleChange(winner),
              override.parent?.id == ai.id else { throw Failure("selection enabled group proposal") }
        await active.apply(override, to: winner)
        let stored = model.personal.value.editableRules
        guard active.saved == override.rule.id, active.monitoredTarget == pinned, model.targets == [pinned],
              stored.rule(id: ai.id)?.enabled == true, stored.rule(id: ai.id)?.followingMembers == [ai.members[0], ai.members[2]],
              stored.parent(of: override.rule.id)?.id == ai.id, stored.rule(id: override.rule.id)?.exit == winner.exit else {
            throw Failure("selection changed sibling or pinned monitor")
        }
        try await selectionCapture(SelectionSaved(run: active, id: override.rule.id).padding(),
                                   "saved", 600, 340, dark: false)
        guard model.saveTargets([chat]), active.monitoredTarget == nil else { throw Failure("selection stale pinned notice") }
    }

    static func selectionCapture(_ view: some View, _ name: String, _ width: CGFloat, _ height: CGFloat, dark: Bool) async throws {
        guard let folder = ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(350))
        host.layoutSubtreeIfNeeded()
        if name == "candidates" {
            window.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(100))
            guard let responder = window.firstResponder, responder !== window else {
                throw Failure("selection keyboard focus")
            }
            window.selectPreviousKeyView(nil)
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure(name) }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(
            to: URL(fileURLWithPath: folder).appendingPathComponent("selection-\(name)-\(Int(width)).png"))
    }

    static func selectionPreview(_ run: SelectionSession, _ change: RuleSheet) async throws {
        guard ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil else { return }
        try await selectionCapture(ServiceSelectionView(model: run.model, request: .init(target: run.target, scope: [])),
                          "empty", 494, 448, dark: false)
        for narrow in [false, true] {
            try await selectionCapture(ServicesView(model: run.model).padding(), "overview", narrow ? 396 : 480, 260, dark: narrow)
            let width: CGFloat = narrow ? 650 : 940
            let height: CGFloat = narrow ? 510 : 650
            try await selectionCapture(ServiceSelectionView(model: run.model, request: .init(target: run.target)),
                              "candidates", width, height, dark: narrow)
            let results = VStack {
                SelectionResults(run: run, narrow: narrow, short: narrow)
                SelectionActions(run: run, narrow: narrow)
            }.padding()
            try await selectionCapture(results, "results", width, height - 100, dark: narrow)
            try await selectionCapture(SelectionMemberChange(run: run, change: change), "member-exit", narrow ? 470 : 480, 300, dark: narrow)
        }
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
        let scoped = SelectionSession(model, .init(target: run.target, source: two.owner))
        guard scoped.selected.map(\.id) == [two.id] else { throw Failure("selection source boundary") }
        run.setTarget(ServiceTarget.presets[0], service: nil)
        let grid = MemberServiceTest(model: model, target: run.target, filter: .init())
        guard grid.measure([one.member, alias.member, two.member]), grid.run.round.count == 2,
              grid.row(alias.id)?.id == one.id else { throw Failure("grid service alias mapping") }
        grid.run.stop(close: true)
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
        let active = SelectionSession(model, .init(target: run.target, selected: [one.id, two.id, chain.id]))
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
