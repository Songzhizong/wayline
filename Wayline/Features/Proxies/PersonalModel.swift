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
        let addresses = Set(servers.compactMap { id, server -> String? in
            guard server.preferences.country.isEmpty, let host = server.endpoint?.host else { return nil }
            let ip = ServerRegion.isIP(host) ? host : resolved[id] ?? ""
            return ServerRegion.isIP(ip) && !ServerRegion.local(ip) ? ip : nil
        })
        countries = countries.filter { addresses.contains($0.key) }
        let pending = Array(addresses.subtracting(countries.keys))
        guard !pending.isEmpty else { return }
        lookupTask = Task(priority: .utility) { [weak self] in
            // Coalesce resolved IPs from the same batch. The lookup runs offline.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            for start in stride(from: 0, to: pending.count, by: 4096) {
                let batch = Array(pending[start..<min(start + 4096, pending.count)])
                guard let codes = try? await lookup(batch), !Task.isCancelled else { return }
                for (ip, code) in zip(batch, codes) { self?.countries[ip] = code }
            }
        }
    }

    var invalidateDelays: (() -> Void)?
    private var refresh: Task<Void, Never>?
    private var observer = UUID()
    private(set) var checkingNodes = Set<PersonalRule.Exit>()
    private(set) var missingNodes = Set<PersonalRule.Exit>()
    private(set) var coverage = [UUID: RuleCoverage.Warning]()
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
            if value.links.contains(where: { $0.source == id && names.contains($0.original) }) ||
                value.rules.contains(where: {
                    if case .node(let source, let name) = $0.exit { return source == id && names.contains(name) }
                    return false
                }) {
                return String(localized: "个人代理或规则仍引用此节点，请先更换引用，再删除或改名。", table: "Proxies")
            }
            return nil
        }
        sources.removalBlocker = { [weak self] id in
            guard let self else { return nil }
            guard !busy, document != nil, failure == nil else { return String(localized: "请先完成个人代理的读取或保存，再删除配置。", table: "Proxies") }
            guard !value.rules.contains(where: {
                if case .node(let source, _) = $0.exit { return source == id }
                return false
            }) else { return String(localized: "个人规则仍在引用此配置，请先更换出口或删除相关规则。", table: "Proxies") }
            for case .node(let source, _) in value.chains.flatMap(\.hops) where source == id {
                return String(localized: "代理链仍在引用此配置，请先编辑或删除相关代理链。", table: "Proxies")
            }
            if value.links.contains(where: { $0.source == id }) ||
               value.groups.contains(where: { $0.memberSources?.contains(id) == true }) {
                return String(localized: "我的代理仍在引用此配置，请先移除关联节点或更改个人策略组的动态来源。", table: "Proxies")
            }
            return nil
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
                    let (value, digest) = try files?.load() ?? (preview(), nil)
                    return (value, digest, try PersonalEditor.document(value), RuleCoverage.warnings(value.rules))
                }.value
                coverage = result.3
                install(result.0, result.1, result.2)
            } catch {
                failure = String(localized: "无法读取个人代理和规则，请检查本地文件和访问权限。", table: "Proxies")
                emit(.libraryReadFailed, nil, error: error)
            }
        }
    }

    private func install(_ library: PersonalLibrary, _ digest: Data?, _ document: SourceDocument) {
        invalidateDelays?()
        self.digest = digest
        self.value = library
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
        let pins = library.rules.compactMap { rule -> PersonalRule.Exit? in
            if case .node = rule.exit { return rule.exit }
            return nil
        }
        var dependencies = Set(library.links.map(\.source) + library.groups.flatMap { $0.memberSources ?? [] })
        for case .node(let source, _) in library.chains.flatMap(\.hops) { dependencies.insert(source) }
        for case .node(let source, _) in pins { dependencies.insert(source) }
        checkingNodes = Set(pins)
        missingNodes = []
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
            catalog = PersonalCatalog(library, document: document)
            return
        }
        if catalog?.revision != library.revision {
            catalog = PersonalCatalog(library, document: document, sources: names)
        }
        refresh = Task { [weak self] in
            var external = [UUID:[SourceRow]]()
            for item in items {
                guard !Task.isCancelled else { return }
                guard !sources.loadFailed, let source = try? await sources.catalog(for: item),
                      !source.blocked else { continue }
                external[item.id] = source.personalEndpoints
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
            let result = await Task.detached { [external] in
                PersonalCatalog(library, document: document, sources: names, external: external)
            }.value
            guard let self, !Task.isCancelled, observer == token else { return }
            checkingNodes = []
            let namesBySource = external.mapValues { Set($0.map(\.title)) }
            missingNodes = Set(pins.filter { pin in
                guard case .node(let source, let name) = pin else { return false }
                return namesBySource[source]?.contains(name) != true
            })
            let proxySources = Set(library.groups.flatMap { $0.memberSources ?? [] })
            if !result.missing.isEmpty || !proxySources.isSubset(of: external.keys) {
                warning = String(localized: "个人代理引用失效，请检查配置来源、服务器引用和代理链。", table: "Proxies")
            }
            invalidateDelays?()
            resolved.removeAll()
            servers = details
            updateCountries()
            catalog = result
        }
    }

    @ObservationIgnored var logEvent: ((ApplicationEvent, UUID?, UUID, LogReason?) -> Void)?
    private func emit(_ event: ApplicationEvent, _ resource: UUID?, operation: UUID = UUID(), error: Error? = nil) {
        logEvent?(event, resource, operation, error.map(LogReason.classify))
    }

    func saveRules(_ rows: [PersonalRule], revision: UUID) async throws {
        do { try await persistRules(rows, revision: revision) }
        catch {
            if !(error is CancellationError) { emit(.rulesFailed, nil, error: error) }
            throw error
        }
    }

    private func persistRules(_ rows: [PersonalRule], revision: UUID) async throws {
        guard !busy, revision == value.revision, failure == nil, document != nil else { throw SourceIssue.stale }
        busy = true
        defer { busy = false }
        let previous = Dictionary(uniqueKeysWithValues: value.rules.map { ($0.id, $0) })
        var required = [UUID:Set<String>]()
        for row in rows {
            let old = previous[row.id]
            guard row.exit != old?.exit || (row.enabled && row != old) else { continue }
            if case .node(let id, let name) = row.exit { required[id, default: []].insert(name) }
            if case .personal(let id) = row.exit, catalog?.missing.contains(id) == true {
                throw SourceIssue.invalid(String(localized: "个人代理引用已失效，请先修复出口。", table: "Proxies"))
            }
        }
        for (id, names) in required {
            guard let sources, !sources.loadFailed, !sources.busy.contains(id),
                  let item = sources.items.first(where: { $0.id == id }) else { throw SourceIssue.stale }
            let source = try await sources.document(for: item, cacheForEditing: false)
            guard !sources.busy.contains(id), !sources.loadFailed, names.isSubset(of: source.personalEndpoints.map(\.title))
            else { throw SourceIssue.invalid(String(localized: "配置节点不可用，请重新选择。", table: "Proxies")) }
        }
        let files = files, old = value, expected = digest
        let result = try await Task.detached {
            let next = try old.replacingRules(rows)
            let doc = try PersonalEditor.document(next)
            return (next, try files?.save(next, expected: expected), doc, RuleCoverage.warnings(rows))
        }.value
        value = result.0
        digest = result.1
        document = result.2
        coverage = result.3
        let operation = UUID()
        for (event, id) in ApplicationEvent.ruleChanges(from: old.rules, to: rows) {
            emit(event, id, operation: operation)
        }
        if rows.isEmpty { paused = false }
        // Rule-only edits also advance the library revision. The running
        // composer must receive a matching catalog even for DIRECT and REJECT.
        observeSources()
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
            var required = [UUID: Set<String>]()
            for case .node(let source, let name) in chain.hops.map(value.resolvedHop) {
                required[source, default: []].insert(name)
            }
            let revisions = sources?.revisions
            for (id, names) in required {
                guard let sources, !sources.loadFailed, !sources.busy.contains(id),
                      let item = sources.items.first(where: { $0.id == id }),
                      let catalog = try? await sources.catalog(for: item), !catalog.blocked,
                      names.isSubset(of: catalog.nodes.map(\.name)) else {
                    throw SourceIssue.invalid(String(localized: "来源已变化，请重新选择有效节点。", table: "Proxies"))
                }
            }
            guard revisions == sources?.revisions, sources?.busy.isDisjoint(with: required.keys) != false
            else { throw SourceIssue.stale }
        default: break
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
