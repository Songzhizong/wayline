import Foundation
import Testing
import WaylineDomain
import WaylineApplication
@testable import WaylinePersistence
@testable import WaylineBridgeMihomo
import Yams

@Test @MainActor func migrateCompleteDataBackup() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let old = root.appending(path: "old")
    func sources(_ base: URL) -> SubscriptionFiles {
        SubscriptionFiles(data: base.appending(path: "Data"), subscriptions: base.appending(path: "Subscriptions"))
    }
    let repo = sources(old)
    let url = URL(string: "https://example.org/feed")!
    var feed = Subscription(name: "示例订阅 A", host: "example.org")
    try repo.register(feed.id, url: url)
    let version = UUID()
    try repo.writeCache(Data("proxies: [{name: Relay, type: socks5, server: relay.example.org, port: 1080}]".utf8),
                        for: feed.id, version: version)
    feed.cacheID = version
    let path = old.appending(path: "local.yaml")
    try Data("rules: ['MATCH,DIRECT']".utf8).write(to: path)
    var local = Subscription(localFile: path)
    let imported = try await repo.prepareImport(path, for: local)
    try repo.registerLocal(local.id)
    let localVersion = UUID()
    try repo.writeCache(#require(imported.content), for: local.id, version: localVersion)
    local.cacheID = localVersion
    try repo.save([feed, local])
    let original = try await repo.document(feed)
    let edited = try await repo.saveOverrides(.fragment(.nodes, nil,
        "{name: Added, type: http, server: example.org, port: 80}"), document: original)
    let link = PersonalLibrary.Link(source: feed.id, original: "Relay", name: "Alias")
    let server = PersonalLibrary.Entry(yaml: "{name: Exit, type: socks5, server: exit.example.org, port: 1080}")
    let chain = PersonalLibrary.Chain(name: "Chain", relay: link.id, exit: server.id)
    let group = PersonalLibrary.Entry(yaml: "{name: Work, type: select, proxies: [Exit, Chain], default-selected: Chain}")
    var library = PersonalLibrary()
    library.servers = [server]
    library.links = [link]
    library.chains = [chain]
    library.groups = [group]
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["example.org"]
    rule.exit = .personal(group.id)
    var pinned = PersonalRule()
    pinned.name = "示例规则 B"
    pinned.addresses = ["login.example.org"]
    pinned.exit = .node(source: feed.id, name: "Relay")
    var disabled = pinned.copy()
    disabled.enabled = false
    disabled.exit = .personal(chain.id)
    library = try library.replacingRules([pinned, rule, disabled])
    library.revision = library.ruleSet.revision
    let originalBytes = try JSONEncoder().encode(library)
    #expect(!String(decoding: originalBytes, as: UTF8.self).contains("ruleRevision"))
    let originalFile = old.appending(path: "Data/personal.json")
    try PrivateFiles.write(originalBytes, to: originalFile)
    let migrated = try PersonalFiles(directory: old.appending(path: "Data")).load().0
    #expect(migrated.rules == library.rules && migrated.revision == library.revision)
    #expect(migrated.ruleSet.revision == library.revision)
    #expect(!String(decoding: try Data(contentsOf: originalFile), as: UTF8.self).contains("personalRules"))
    let copies = try FileManager.default.contentsOfDirectory(at: old.appending(path: "Recovery/BeforeRuleSplit"),
                                                           includingPropertiesForKeys: nil)
    #expect(copies.count == 1)
    #expect(try Data(contentsOf: #require(copies.first)) == originalBytes)
    let store = SettingsStore(repository: SettingsFiles(directory: old))
    let login = try ProxyLogin(username: "example", password: UUID().uuidString)
    try #require(store.saveProxy(store.settings.proxy, newLogin: login))
    var dns = DNSSettings()
    dns.capacity = 2048
    try DNSFiles(root: old).save(dns)
    var state = SessionState()
    state.mockProfile = local.id.uuidString
    state.mockSelections[state.mockProfile] = [PersonalLibrary.key(group.id): PersonalLibrary.key(chain.id)]
    try SettingsFiles(directory: old).saveState(state)
    let favorite = PersonalLibrary.key(server.id)
    try await JSONFavorites(directory: old.appending(path: "Data")).save([favorite])
    let files = MaintenanceFiles(root: old)
    let password = UUID().uuidString
    let legacy = try files.snapshot(store.settings, state: state, login: store.login(), includeSources: true)
    let previous = try SettingsArchive.readBackup(legacy.encrypted(password: password), password: password)
    let legacyTarget = root.appending(path: "legacy")
    _ = try MaintenanceFiles(root: legacyTarget).restore(previous,
        store: SettingsStore(repository: SettingsFiles(directory: legacyTarget)))
    let reopenedLegacy = try PersonalFiles(directory: legacyTarget.appending(path: "Data")).load().0
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    #expect(try encoder.encode(reopenedLegacy) == encoder.encode(library))
    let splitFiles = PersonalFiles(directory: old.appending(path: "Data"))
    library = try library.replacingRules([pinned, rule, disabled])
    _ = try splitFiles.saveRules(library, expected: splitFiles.load().1)
    #expect(library.revision != library.ruleSet.revision)
    let archive = try files.dataBackup(settings: store.settings, state: SettingsFiles(directory: old).loadState(),
                                       login: store.login(), includeSources: true)
    for key in [nil, password] {
        let file = root.appending(path: key == nil ? "backup.zip" : "backup.wlbackup")
        try files.writeBackup(archive, password: key, to: file)
        let bytes = try SettingsArchive.readBackupFile(file)
        #expect(try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(SettingsArchive.requiresPassword(bytes) == (key != nil))
        if key == nil {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            check.arguments = ["-tqq", file.path]
            try check.run()
            check.waitUntilExit()
            #expect(check.terminationStatus == 0)
        } else {
            #expect(throws: (any Error).self) { try SettingsArchive.readBackup(bytes, password: UUID().uuidString) }
        }
        var damaged = bytes
        damaged[damaged.count / 2] ^= 1
        #expect(throws: (any Error).self) { try SettingsArchive.readBackup(damaged, password: key) }
        let decoded = try SettingsArchive.readBackup(bytes, password: key)
        let target = root.appending(path: UUID().uuidString)
        let fresh = SettingsStore(repository: SettingsFiles(directory: target))
        let destination = MaintenanceFiles(root: target)
        #expect(try destination.restore(decoded, store: fresh) == 2)
        let reopened = SettingsStore(repository: SettingsFiles(directory: target))
        #expect(try reopened.login() == login)
        #expect(reopened.state == state)
        #expect(try DNSFiles(root: target).read() == dns)
        let data = target.appending(path: "Data")
        #expect(try await JSONFavorites(directory: data).load() == [favorite])
        let restored = sources(target)
        #expect(try restored.load() == repo.load())
        #expect(try restored.address(feed.id) == url)
        let other = try await restored.document(feed)
        #expect(other.mergedText == edited.mergedText)
        let primary = try await restored.document(local)
        let saved = try PersonalFiles(directory: data).load().0
        #expect(saved.rules == [pinned, rule, disabled])
        #expect(try encoder.encode(saved) == encoder.encode(library))
        let input = try compilationInput(primary, others: [other], library: saved)
        let outdated = try saved.replacingRules([rule])
        #expect(throws: (any Error).self) {
            try MihomoCompiler.compile(.init(configuration: input.configuration, documents: input.documents,
                                             library: outdated, settings: input.settings, target: input.target))
        }
        let result = try MihomoCompiler.compile(input)
        let yaml = try YAML.parse(String(decoding: result.yaml, as: UTF8.self))
        let relay = try result.names.resolve(PersonalLibrary.key(link.id))
        let route = try result.names.resolve(PersonalLibrary.key(chain.id))
        let exit = try result.names.resolve(PersonalLibrary.key(server.id))
        let proxies = try #require(yaml["proxies"]?.sequence)
        #expect(proxies.first { $0["name"]?.string == route }?["dialer-proxy"]?.string == relay)
        let selected = try #require(yaml["proxy-groups"]?.sequence?.first)
        #expect(selected["proxies"]?.array(of: String.self) == [exit, route])
        #expect(selected["default-selected"]?.string == route)
        let name = try #require(selected["name"]?.string)
        #expect(yaml["rules"]?.array(of: String.self).contains { $0.contains("example.org") && $0.contains(name) } == true)
        var modified = feed
        modified.name = "示例订阅 B"
        try restored.save([modified, local])
        _ = try destination.restore(decoded, store: reopened, mode: .merge)
        #expect(try restored.load().first?.name == modified.name)
        // A local revision with the same ID lost the relay. A merge must not silently break the chain.
        try restored.writeCache(Data("proxies: [{name: Another, type: socks5, server: example.org, port: 1080}]".utf8),
                                for: feed.id, version: version)
        #expect(throws: MaintenanceFiles.RestoreFailure.incompatibleResources) {
            try destination.restore(decoded, store: reopened, mode: .merge)
        }
        #expect(try restored.load().first?.name == modified.name)
        _ = try destination.restore(decoded, store: reopened, mode: .replace)
        #expect(try await restored.document(feed).mergedText == edited.mergedText)
        #expect(try restored.load() == repo.load())
    }
}

@Test @MainActor func legacyEncryptedRestoreSeparatesPersonalDataFromSources() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appending(path: "input")
    let output = root.appending(path: "output")
    func sources(_ base: URL) -> SubscriptionFiles {
        SubscriptionFiles(data: base.appending(path: "Data"), subscriptions: base.appending(path: "Subscriptions"))
    }
    let shared = Subscription(name: "示例订阅 A", host: "example.org")
    var missing = Subscription(name: "示例订阅 B", host: "example.org")
    missing.automatic = true
    for item in [shared, missing] {
        try sources(input).register(item.id, url: URL(string: "https://example.org/backup")!)
    }
    try sources(input).save([shared, missing])
    var rule = PersonalRule()
    rule.name = "示例规则"
    rule.addresses = ["login.example.org"]
    rule.exit = .reject
    var original = try PersonalLibrary().replacingRules([rule])
    original.revision = original.ruleSet.revision // Early backups had no separate rule revision.
    _ = try PersonalFiles(directory: input.appending(path: "Data")).save(original, expected: nil)
    let snapshot = try MaintenanceFiles(root: input).snapshot(AppSettings(), state: nil, login: nil, includeSources: true)
    let password = UUID().uuidString
    let archive = try SettingsArchive.readBackup(snapshot.encrypted(password: password), password: password)
    try #require(archive.format == nil && archive.containsPersonal)

    var local = shared
    local.name = "示例订阅 C"
    let extra = Subscription(name: "示例订阅 D", host: "example.org")
    let address = URL(string: "https://example.org/local")!
    let repo = sources(output)
    for item in [local, extra] { try repo.register(item.id, url: address) }
    try repo.save([local, extra])
    var edited = rule
    edited.addresses = ["*.example.org"]
    var list = PersonalRule.blocklist(named: "示例名单")
    list.addresses = ["blocked.example.org"]
    var library = try PersonalLibrary().replacingRules([list, edited])
    library.servers = [.init(yaml: "{name: Example, type: socks5, server: example.org, port: 1080}")]
    let files = PersonalFiles(directory: output.appending(path: "Data"))
    let before = try files.save(library, expected: nil)
    let destination = MaintenanceFiles(root: output)
    let store = SettingsStore(repository: SettingsFiles(directory: output))

    let conflict = output.appending(path: "settings.json")
    try Data("invalid".utf8).write(to: conflict)
    #expect(throws: (any Error).self) { try destination.restore(archive, store: store, mode: .replace) }
    #expect(try files.load().1 == before)
    #expect(try repo.load() == [local, extra])
    try FileManager.default.removeItem(at: conflict)

    #expect(try destination.restore(archive, store: store, mode: .replace) == 1)
    let restored = try files.load().0
    #expect(restored.rules == [rule])
    #expect(restored.servers.isEmpty)
    #expect(restored.ruleSet.revision == original.revision)
    missing.automatic = false
    #expect(try repo.load() == [local, extra, missing])
    #expect(try repo.address(shared.id) == address)

    _ = try files.save(library, expected: files.load().1)
    #expect(try destination.restore(archive, store: store, mode: .merge) == 0)
    let merged = try files.load().0
    #expect(merged.rules.last == edited && merged.rules.first?.addresses == list.addresses)
    #expect(merged.endpoints == library.endpoints)
}

@Test @MainActor func portableBackupScopesAndRollback() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appending(path: "input")
    let output = root.appending(path: "output")
    let files = MaintenanceFiles(root: input)
    let destination = MaintenanceFiles(root: output)
    let store = SettingsStore(repository: SettingsFiles(directory: output))
    let data = output.appending(path: "Data")
    let repo = SubscriptionFiles(data: data, subscriptions: output.appending(path: "Subscriptions"))
    let source = Subscription(name: "示例订阅 A", host: "example.org")
    let address = URL(string: "https://example.org/")!
    try repo.register(source.id, url: address)
    try repo.save([source])
    try await JSONFavorites(directory: data).save(["one"])
    var dns = DNSSettings()
    dns.capacity = 1024
    try DNSFiles(root: output).save(dns)
    var settings = AppSettings()
    settings.advanced.retentionDays = 14
    let full = try files.dataBackup(settings: settings, state: SessionState(), login: nil, includeSources: true)
    let archive = try SettingsArchive.readBackup(full.backup(password: nil))
    let personal = PersonalFiles(directory: data)
    var originalRule = PersonalRule()
    originalRule.name = "示例规则"
    originalRule.exit = .reject
    originalRule.addresses = ["example.org"]
    let before = try personal.save(PersonalLibrary().replacingRules([originalRule]), expected: nil)
    let conflict = output.appending(path: "settings.json")
    try Data("invalid".utf8).write(to: conflict)
    #expect(throws: (any Error).self) { try destination.restore(archive, store: store, mode: .replace) }
    #expect(try personal.load().1 == before)
    #expect(try repo.load() == [source])
    #expect(try repo.address(source.id) == address)
    #expect(try DNSFiles(root: output).read() == dns)
    #expect(try await JSONFavorites(directory: data).load() == ["one"])
    try FileManager.default.removeItem(at: conflict)
    let partial = try files.dataBackup(settings: nil, state: SessionState(), login: nil, includeSources: false)
    let decoded = try SettingsArchive.readBackup(partial.backup(password: nil))
    #expect(!decoded.hasSettings && !decoded.hasResources && decoded.containsFavorites)
    _ = try destination.restore(decoded, store: store, mode: .replace)
    #expect(try await JSONFavorites(directory: data).load().isEmpty)
    #expect(try DNSFiles(root: output).read() == dns)
    #expect(try repo.load() == [source])
    _ = try destination.restore(archive, store: store, mode: .replace)
    #expect(try repo.load().isEmpty)
    #expect(try DNSFiles(root: output).read() == DNSSettings())
    #expect(store.settings.advanced == settings.advanced)
}

@Test @MainActor func migrateFileProviderAndCrossSourceLinks() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let from = root.appending(path: "input")
    let to = root.appending(path: "output")
    let directory = from.appending(path: "Subscriptions")
    let source = SubscriptionFiles(data: from.appending(path: "Data"), subscriptions: directory)
    var feed = Subscription(name: "示例订阅 A", host: "example.org")
    try source.register(feed.id, url: URL(string: "https://example.org/feed")!)
    let version = UUID()
    try source.writeCache(Data("proxies: [{name: Relay, type: socks5, server: relay.example.org, port: 1080}]".utf8),
                          for: feed.id, version: version)
    feed.cacheID = version
    var local = Subscription(localFile: from.appending(path: "local.yaml"))
    let id = UUID()
    local.cacheID = id
    let yaml = """
    rule-providers:
      Sample: {type: file, behavior: domain, path: rules/sample.yaml}
      Empty: {type: file, behavior: classical, format: text, path: rules/empty.txt, payload: ['DOMAIN,example.org']}
    rules: ['RULE-SET,Empty,REJECT', 'RULE-SET,Sample,DIRECT', 'MATCH,DIRECT']
    """
    var links = ConfigurationLinks()
    links.defaults.nodes = [feed.id]
    let bytes = try LocalContent(yaml: Data(yaml.utf8), links: links).encoded()
    try SourceFiles(directory: directory).insert(JSONEncoder().encode(SourceAddress(url: nil)), id: local.id)
    try source.writeCache(bytes, for: local.id, version: id)
    try source.save([feed, local])
    let path = "Subscriptions/\(local.id.uuidString)/Providers/rules/sample.yaml"
    let files = MaintenanceFiles(root: from)
    #expect(throws: (any Error).self) {
        try files.dataBackup(settings: nil, state: nil, login: nil, includeSources: true)
    }
    let payload = Data("payload: ['example.org']".utf8)
    try PrivateFiles.write(payload, to: from.appending(path: path))
    let empty = "Subscriptions/\(local.id.uuidString)/Providers/rules/empty.txt"
    let file = from.appending(path: empty)
    let manager = FileManager.default
    for kind in ["missing", "directory", "symlink", "hardlink", "oversize"] {
        switch kind {
        case "directory": try manager.createDirectory(at: file, withIntermediateDirectories: false)
        case "symlink": try manager.createSymbolicLink(at: file, withDestinationURL: from.appending(path: path))
        case "hardlink": try manager.linkItem(at: from.appending(path: path), to: file)
        case "oversize":
            try PrivateFiles.write(Data(), to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(SubscriptionPayload.byteLimit + 1))
            try handle.close()
        default: break
        }
        #expect(throws: (any Error).self) {
            try files.dataBackup(settings: nil, state: nil, login: nil, includeSources: true)
        }
        if kind != "missing" { try manager.removeItem(at: file) }
    }
    try PrivateFiles.write(Data(), to: file)
    let snapshot = try files.dataBackup(settings: nil, state: nil, login: nil, includeSources: true)
    let destination = MaintenanceFiles(root: to)
    let store = SettingsStore(repository: SettingsFiles(directory: to))
    for key in [nil, UUID().uuidString] {
        let decoded = try SettingsArchive.readBackup(snapshot.backup(password: key), password: key)
        for mode in [MaintenanceFiles.RestoreMode.replace, .merge] {
            if mode == .replace { try? manager.removeItem(at: to.appending(path: empty)) }
            _ = try destination.restore(decoded, store: store, mode: mode)
            let restored = SubscriptionFiles(data: to.appending(path: "Data"), subscriptions: to.appending(path: "Subscriptions"))
            #expect(try await restored.document(local).links == links)
            #expect(try Data(contentsOf: to.appending(path: path)) == payload)
            #expect(try Data(contentsOf: to.appending(path: empty)) == Data())
        }
    }
    let decoded = try SettingsArchive.readBackup(snapshot.backup(password: nil))
    var broken = decoded
    broken.sources.removeFirst()
    #expect(throws: (any Error).self) { try broken.backup(password: nil) }
}

@Test @MainActor func unifiedRestoreAcceptsLegacySettingsOnly() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = MaintenanceFiles(root: root)
    let store = SettingsStore(repository: SettingsFiles(directory: root))
    let login = try ProxyLogin(username: "example", password: UUID().uuidString)
    try #require(store.saveProxy(store.settings.proxy, newLogin: login))
    let id = store.settings.proxy.credentialID
    var dns = DNSSettings()
    dns.capacity = 2048
    try DNSFiles(root: root).save(dns)
    var legacy = AppSettings()
    legacy.advanced.retentionDays = 14
    let file = root.appending(path: "legacy.zip")
    try SettingsArchive(settings: legacy).plainSettings().write(to: file)
    let archive = try SettingsArchive.readBackup(SettingsArchive.readBackupFile(file))
    #expect(archive.hasSettings && !archive.hasResources && archive.dns == nil && archive.state == nil)
    #expect(store.settings.advanced != legacy.advanced)
    _ = try files.restore(archive, store: store)
    #expect(store.settings.advanced == legacy.advanced)
    #expect(store.settings.proxy.credentialID == id)
    #expect(try store.login() == login)
    #expect(try DNSFiles(root: root).read() == dns)
    let state = try JSONEncoder().encode(SessionState())
    #expect(throws: (any Error).self) { try SettingsArchive.readBackup(state) }
    #expect(throws: (any Error).self) { try SettingsArchive.readBackup(Data("{}".utf8)) }
    try Data(count: SettingsArchive.plainLimit + 1).write(to: file)
    #expect(throws: (any Error).self) { try SettingsArchive.readBackupFile(file) }
}
