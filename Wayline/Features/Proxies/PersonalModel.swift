import Foundation
import Observation
import WaylineApplication
import WaylineDomain
import WaylinePersistence

struct PersonalServer: Sendable, Equatable {
    let endpoint: ServerEndpoint?
    let preferences: ServerPreferences
    let original: String?
}

@MainActor @Observable
final class PersonalModel {
    private(set) var value = PersonalLibrary()
    var configuredRules: [PersonalRule] { value.rules.filter { !$0.isEmptyBlocklist } }
    private(set) var document: SourceDocument?
    private(set) var catalog: PersonalCatalog?
    private(set) var busy = false
    private(set) var servers = [String:PersonalServer]()
    private(set) var countries = [String:String]()
    private(set) var resolved = [String:String]()
    @ObservationIgnored var lookup: (@Sendable ([String]) async throws -> [String])?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?

    func unresolved(_ node: ProxyNode) -> Bool {
        // Direct configuration hops can be placeholders without a personal resource ID.
        catalog?.unresolved.contains(node.id) == true || (node.transport == "引用" && node.source == "引用失效")
    }

    func region(_ node: ProxyNode) -> ServerRegion {
        if unresolved(node) { return .unknown }
        let server = servers[node.id]
        let name = server?.original == node.name ? node.name : node.name + " " + (server?.original ?? "")
        return .identify(manual: server?.preferences.country ?? "", host: server?.endpoint?.host ?? "",
                         resolved: resolved[node.id], countries: countries, name: name)
    }

    /// A chain's display name can mention several countries. Only its exit determines the flag.
    func memberRegion(_ node: ProxyNode) -> ServerRegion? {
        if servers[node.id] != nil { return region(node) }
        guard node.id.hasPrefix("personal:"),
              let chain = value.chains.first(where: { PersonalLibrary.key($0.id) == node.id }) else { return nil }
        guard let catalog, !catalog.unresolved.contains(node.id),
              let exit = catalog.endpoint(chain.exit) else { return .unknown }
        return region(exit)
    }

    // Only an independent connection check can report the actual remote IP.
    func remember(_ ip: String?, for id: String) {
        guard resolved[id] != ip, let server = servers[id], let host = server.endpoint?.host,
              !ServerRegion.isIP(host), server.preferences.country.isEmpty else { return }
        resolved[id] = ip
        updateCountries()
    }

    func clearResolved() {
        guard !resolved.isEmpty else { return }
        resolved.removeAll()
        updateCountries()
    }

    private func updateCountries() {
        lookupTask?.cancel()
        guard let lookup else { return }
        lookupTask = Task(priority: .utility) { [weak self] in
            // Coalesce both the scan and the lookup across a burst of results.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let pending = self?.pendingCountries() else { return }
            for start in stride(from: 0, to: pending.count, by: 4096) {
                let batch = Array(pending[start..<min(start + 4096, pending.count)])
                guard let codes = try? await lookup(batch), !Task.isCancelled else { return }
                for (ip, code) in zip(batch, codes) { self?.countries[ip] = code }
            }
        }
    }

    private func pendingCountries() -> [String] {
        let addresses = Set(servers.compactMap { id, server -> String? in
            guard server.preferences.country.isEmpty, let host = server.endpoint?.host else { return nil }
            let ip = ServerRegion.isIP(host) ? host : resolved[id] ?? ""
            return ServerRegion.isIP(ip) && !ServerRegion.local(ip) ? ip : nil
        })
        countries = countries.filter { addresses.contains($0.key) }
        return Array(addresses.subtracting(countries.keys))
    }

    var invalidateDelays: (() -> Void)?
    private var refresh: Task<Void, Never>?
    var resolvingReferences: Bool { refresh != nil }
    private var observer = UUID()
    private(set) var snapshotRevision = UUID()
    private let ruleModel = PersonalRuleModel()
    var checkingNodes: Set<PersonalRule.Exit> { ruleModel.checkingNodes }
    var missingNodes: Set<PersonalRule.Exit> { ruleModel.missingNodes }
    var coverage: [UUID: RuleCoverage.Warning] { ruleModel.coverage }
    private(set) var paused = false
    private var confirmedPause = false
    var confirmPause = false

    func toggleRules() {
        if paused || confirmedPause {
            paused.toggle()
            emit(paused ? .rulesPaused : .rulesResumed, nil)
        }
        else { confirmPause = true }
    }

    func pauseRules() {
        confirmedPause = true
        paused = true
        emit(.rulesPaused, nil)
    }

    var warning: String?
    var failure: String?
    var groups: [ProxyGroup] { catalog?.groups ?? [] }
    var sources: SubscriptionStore?
    private var files: PersonalFiles?
    private var digest: Data?

    func configure(_ files: PersonalFiles?, sources: SubscriptionStore,
                   preview: @escaping @Sendable () throws -> PersonalLibrary = { PersonalLibrary() }) {
        self.files = files
        self.sources = sources
        sources.nodeBlocker = { [weak self] id, names in
            guard let self, !busy, document != nil, failure == nil else { return String(localized: "请等待个人代理载入后再修改节点。", table: "Proxies") }
            if value.chains.contains(where: { chain in
                chain.hops.contains { hop in
                    if case .node(let source, let name) = hop { return source == id && names.contains(name) }
                    return false
                }
            }) { return String(localized: "代理链仍在引用此节点，请先编辑代理链。", table: "Proxies") }
            if value.groupNodes.contains(where: { $0.source == id && names.contains($0.original) }) ||
                value.links.contains(where: { $0.source == id && names.contains($0.original) }) ||
                value.rules.contains(where: {
                    if case .node(let source, let name) = $0.exit { return source == id && names.contains(name) }
                    return false
                }) {
                return String(localized: "个人代理、策略组或规则仍引用此节点，请先更换引用。", table: "Proxies")
            }
            return nil
        }
        sources.removalBlocker = { [weak self] id in
            guard let self else { return nil }
            guard !busy, document != nil, failure == nil else { return String(localized: "请先完成个人代理的读取或保存，再删除配置。", table: "Proxies") }
            switch value.references(to: id, document: document).first?.kind {
            case .rule, .ruleGroup:
                return String(localized: "分流规则仍在引用此配置，请先更换出口或删除相关规则。", table: "Proxies")
            case .chain:
                return String(localized: "代理链仍在引用此配置，请先编辑或删除相关代理链。", table: "Proxies")
            case .link, .group:
                return String(localized: "我的代理仍在引用此配置，请先移除关联节点或更改个人策略组的动态来源。", table: "Proxies")
            default: return nil
            }
        }
        reload(preview: preview)
    }

    func reload() { reload(preview: { PersonalLibrary() }) }

    private func reload(preview: @escaping @Sendable () throws -> PersonalLibrary) {
        guard !busy else { return }
        if files == nil && document != nil { observeSources(); return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let files = files
                let result = try await Task.detached {
                    let (value, digest) = try files?.load() ?? (preview().binding(PersonalFiles.bundledServices()), nil)
                    return (value, digest, try PersonalEditor.document(value))
                }.value
                install(result.0, result.1, result.2)
            } catch {
                if case PersonalFiles.ReadFailure.incompatibleRules = error {
                    failure = String(localized: "分流规则文件损坏或版本不兼容，已保留原件。请检查文件或使用兼容版本。", table: "Rules")
                } else {
                    failure = String(localized: "无法读取个人代理和规则，请检查本地文件和访问权限。", table: "Proxies")
                }
                emit(.libraryReadFailed, nil, error: error)
            }
        }
    }

    private func install(_ library: PersonalLibrary, _ digest: Data?, _ document: SourceDocument) {
        invalidateDelays?()
        self.digest = digest
        self.value = library
        snapshotRevision = UUID()
        ruleModel.install(library.ruleSet, sources: sources)
        if library.rules.isEmpty { paused = false }
        self.document = document
        if failure != nil { emit(.libraryRecovered, nil) }
        failure = nil
        observeSources()
    }

    // Only linked servers need address metadata. Never retain the source document.
    private func observeSources() {
        guard let sources, let document else { return }
        refresh?.cancel()
        let token = UUID()
        observer = token
        let library = value
        var details = [String:PersonalServer]()
        for (entry, row) in zip(library.servers, document[.nodes]) {
            details[PersonalLibrary.key(entry.id)] = PersonalServer(endpoint: ServerEndpoint(row.values),
                preferences: entry.preferences ?? .init(), original: nil)
        }
        for link in library.links {
            details[PersonalLibrary.key(link.id)] = PersonalServer(endpoint: nil,
                preferences: link.preferences ?? .init(), original: link.original)
        }
        if catalog?.revision != library.revision {
            resolved.removeAll()
            servers = details
            updateCountries()
        }
        var dependencies = Set(library.links.map(\.source) + library.groups.flatMap { $0.memberSources ?? [] })
        dependencies.formUnion(library.groupNodes.map(\.source))
        dependencies.formUnion(library.chains.flatMap(\.hops).compactMap(\.sourceID))
        let items = withObservationTracking {
            _ = sources.revisions
            _ = sources.loadFailed
            return sources.items.filter { dependencies.contains($0.id) }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard self?.observer == token else { return }
                self?.observeSources()
            }
        }
        let names = Dictionary(uniqueKeysWithValues: items.map { ($0.id, sources.displayLabel(for: $0)) })
        warning = nil
        guard !dependencies.isEmpty else {
            refresh = nil
            catalog = PersonalCatalog(library, document: document)
            return
        }
        if catalog?.revision != library.revision {
            catalog = PersonalCatalog(library, document: document, sources: names)
        }
        refresh = Task { [weak self] in
            var external = [UUID:[SourceRow]]()
            var groupNames = [String:String]()
            for item in items {
                guard !Task.isCancelled else { return }
                guard !sources.loadFailed, let source = try? await sources.catalog(for: item),
                      !source.blocked else { continue }
                external[item.id] = source.personalEndpoints
                if source.definitions.isEmpty && (!source.subscriptionNodes.isEmpty || !source.providers.isEmpty) {
                    groupNames[source.key + ":auto"] = String(localized: "节点选择", table: "Subscriptions")
                }
                for row in source.definitions {
                    if let id = row.values["id"] { groupNames[id] = row.title }
                }
                let links = library.links.filter { $0.source == item.id }
                if !links.isEmpty, let doc = try? await sources.document(for: item, cacheForEditing: false) {
                    for link in links {
                        guard let row = doc[.nodes].first(where: { $0.title == link.original }),
                              row.values["dialer-proxy", default: ""].isEmpty else { continue }
                        details[PersonalLibrary.key(link.id)] = PersonalServer(endpoint: ServerEndpoint(row.values),
                            preferences: link.preferences ?? .init(), original: link.original)
                    }
                }
            }
            let result = await Task.detached { [external, groupNames] in
                PersonalCatalog(library, document: document, sources: names, external: external, externalGroups: groupNames)
            }.value
            guard let self, !Task.isCancelled, observer == token else { return }
            if !result.invalidGroups.isEmpty || !result.missing.isEmpty {
                warning = String(localized: "个人代理引用失效，请检查配置来源、服务器、代理链和策略组。", table: "Proxies")
            }
            invalidateDelays?()
            resolved.removeAll()
            servers = details
            updateCountries()
            catalog = result
            refresh = nil
        }
    }

    @ObservationIgnored var logEvent: ((ApplicationEvent, UUID?, UUID, LogReason?) -> Void)?
    private func emit(_ event: ApplicationEvent, _ resource: UUID?, operation: UUID = UUID(), error: Error? = nil) {
        logEvent?(event, resource, operation, error.map(LogReason.classify))
    }

    func activate(_ candidate: ServiceUpdates.Candidate, from updates: ServiceUpdates) throws {
        guard !busy, failure == nil, document != nil else { throw SourceIssue.stale }
        try updates.activate(candidate, expected: digest)
        value = value.binding(candidate.services)
        ruleModel.install(value.ruleSet, sources: sources)
    }

    // Emit only on a completed rule write. Loading or rebinding a library isn't a save.
    struct RuleSave: Equatable {
        let revision: UUID
        let subject: UUID?
    }
    private(set) var lastRuleSave: RuleSave?

    func saveRules(_ rows: [PersonalRule], revision: UUID) async throws {
        do { try await persistRules(rows, revision: revision) }
        catch {
            if !(error is CancellationError) { emit(.rulesFailed, nil, error: error) }
            throw error
        }
    }

    private func persistRules(_ rows: [PersonalRule], revision: UUID) async throws {
        guard !busy, revision == value.ruleSet.revision, failure == nil, document != nil else { throw SourceIssue.stale }
        busy = true
        defer { busy = false }
        let old = value
        let result = try await ruleModel.save(rows, in: old, files: files, expected: digest,
                                              sources: sources, catalog: catalog)
        value = result.0
        digest = result.1
        snapshotRevision = UUID()
        ruleModel.install(value.ruleSet, sources: sources)
        let operation = UUID()
        let changes = ApplicationEvent.ruleChanges(from: old.editableRules, to: value.editableRules)
        let subjects = Set(changes.compactMap { $0.1 })
        lastRuleSave = RuleSave(revision: value.ruleSet.revision, subject: subjects.count == 1 ? subjects.first : nil)
        for (event, id) in changes {
            emit(event, id, operation: operation)
        }
        if rows.isEmpty { paused = false }
    }

    func save(_ change: PersonalLibrary.Change, revision: UUID) async throws {
        do { try await persistChange(change, revision: revision) }
        catch {
            if !(error is CancellationError) { emit(.proxyFailed, nil, error: error) }
            throw error
        }
    }

    private func persistChange(_ change: PersonalLibrary.Change, revision: UUID) async throws {
        guard !busy, revision == value.revision, document != nil, failure == nil else { throw SourceIssue.stale }
        busy = true
        defer { busy = false }
        var required = [UUID: Set<Data>]()
        switch change {
        case .remove(let id):
            if let reason = sources?.resourceBlocker?(PersonalLibrary.key(id)) { throw SourceIssue.invalid(reason) }
        case .link(let link), .rebind(let link):
            guard let sources, !sources.loadFailed, let item = sources.items.first(where: { $0.id == link.source }),
                  !sources.busy.contains(item.id),
                  try await sources.document(for: item, cacheForEditing: false).personalEndpoints.contains(where: { $0.title == link.original }) else {
                throw SourceIssue.invalid(String(localized: "来源已变化，请重新选择有效节点。", table: "Proxies"))
            }
        case .chain(let chain):
            for case .node(let source, let name) in chain.hops.map(value.resolvedHop) {
                required[source, default: []].insert(Data(name.utf8))
            }
        case .resource(_, _, _, let nodes, _):
            for node in nodes { required[node.source, default: []].insert(Data(node.original.utf8)) }
        }
        if !required.isEmpty {
            let revisions = sources?.revisions
            for (id, names) in required {
                guard let sources, !sources.loadFailed, !sources.busy.contains(id),
                      let item = sources.items.first(where: { $0.id == id }),
                      let catalog = try? await sources.catalog(for: item), !catalog.blocked,
                      names.isSubset(of: catalog.nodes.map { Data($0.name.utf8) }) else {
                    throw SourceIssue.invalid(String(localized: "来源已变化，请重新选择有效节点。", table: "Proxies"))
                }
            }
            guard revisions == sources?.revisions, sources?.busy.isDisjoint(with: required.keys) != false
            else { throw SourceIssue.stale }
        }
        let files = files, old = value, expected = digest
        let result = try await Task.detached {
            let next = try PersonalEditor.applying(change, to: old)
            let doc = try PersonalEditor.document(next)
            return (next, try files?.save(next, expected: expected), doc)
        }.value
        install(result.0, result.1, result.2)
        let (event, id) = ApplicationEvent.proxyChange(change, from: old, to: result.0)
        emit(event, id)
    }
}
