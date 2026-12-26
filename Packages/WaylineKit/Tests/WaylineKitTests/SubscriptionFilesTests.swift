import Foundation
import Synchronization
import Testing
import WaylineApplication
import WaylineDomain
@testable import WaylinePersistence

private final class TestSecrets: SubscriptionSecrets {
    let entries = Mutex([UUID: Data]())
    func insert(_ data: Data, id: UUID) { entries.withLock { $0[id] = data } }
    func read(_ id: UUID) throws -> Data {
        guard let value = entries.withLock({ $0[id] }) else { throw Subscription.Failure.credentials }
        return value
    }
    func delete(_ id: UUID) { entries.withLock { $0[id] = nil } }
}

@Test func subscriptionAddresses() {
    #expect(subscriptionURL("  https://example.org/path?x=1\n")?.host == "example.org")
    for value in ["file:///tmp/a", "https://", "https://a:b@example.org", "http://example.org:70000"] {
        #expect(subscriptionURL(value) == nil)
    }
}

@Test func subscriptionHeaders() {
    let payload = SubscriptionPayload(data: Data(), userInfo:
        "upload=536870912; download=1073741824; total=2147483648; expire=1893456000")
    #expect(payload.usage?.used == 1.5)
    #expect(payload.usage?.total == 2)
    #expect(payload.expiry?.timeIntervalSince1970 == 1893456000)
    let invalid = SubscriptionPayload(data: Data(), userInfo: "total=0; upload=-5; expire=0")
    #expect(invalid.usage == nil)
    #expect(invalid.expiry == nil)
}

@Test func subscriptionValidation() throws {
    for document in ["<html>login</html>", "proxies: [", "proxies: [oops]", "proxies: []",
                     "error: expired", "rules: [MATCH]\n---\nother: value", "port: 8080"] {
        #expect(throws: Subscription.Failure.invalid) {
            try SubscriptionPayload(data: Data(document.utf8)).validate()
        }
    }
    try SubscriptionPayload(data: Data("proxy-providers:\n  A: {type: http}".utf8)).validate()
}

@MainActor private func settle(_ store: SubscriptionStore) async throws {
    for _ in 0..<500 where !store.busy.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    try #require(store.busy.isEmpty)
}

@Test @MainActor func subscriptionPersistenceAndRecovery() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = TestSecrets()
    let yaml = "proxies:\n  - {name: Tokyo, type: http, server: example.org, port: 80}"
    let url = try #require(subscriptionURL("https://example.org/private-path"))
    func files(_ content: String) -> SubscriptionFiles {
        SubscriptionFiles(data: root, subscriptions: root, secrets: secrets) { address in
            guard address == url else { throw Subscription.Failure.credentials }
            return SubscriptionPayload(data: Data(content.utf8), userInfo: "upload=123; total=1000")
        }
    }
    let item = Subscription(name: "First", host: "example.org")
    let store = SubscriptionStore(repository: files(yaml))
    #expect(store.add(item, url: url))
    store.edit(item.id) { $0.name = "Renamed"; $0.hours = 24 }
    try await settle(store)
    let version = try #require(store.selected?.cacheID)
    let folder = root.appending(path: item.id.uuidString)
    let file = folder.appending(path: "\(version).yaml")
    let stored = try Data(contentsOf: file)
    #expect(stored.range(of: Data("Tokyo".utf8)) != nil)
    let json = try String(contentsOf: root.appending(path: "subscriptions.json"), encoding: .utf8)
    #expect(!json.contains("private-path"))
    let reopened = SubscriptionStore(repository: files("<html>error</html>"))
    #expect(reopened.selected?.name == "Renamed")
    #expect(reopened.selected?.hours == 24)
    reopened.refresh(item.id)
    try await settle(reopened)
    #expect(reopened.selected?.failed == true)
    #expect(reopened.selected?.sizeKB == 1)
    #expect(reopened.selected?.usage != nil)
    #expect(try Data(contentsOf: file) == stored)
    store.reload()
    store.refresh(item.id)
    try await settle(store)
    #expect(store.selected?.history.first?.result == .unchanged)
    #expect(store.selected?.cacheID == version)
    let changed = SubscriptionStore(repository: files(yaml + "\nmode: rule"))
    changed.refresh(item.id)
    try await settle(changed)
    #expect(changed.selected?.cacheID != version)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    changed.refresh(item.id)
    changed.remove(item.id)
    #expect(try files(yaml).load().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(secrets.entries.withLock { $0.isEmpty })
}

@Test @MainActor func corruptSubscriptionMetadataIsPreserved() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "subscriptions.json")
    try Data("broken".utf8).write(to: file)
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: files)
    #expect(store.loadFailed)
    #expect(!store.add(Subscription(name: "Test", host: "example.org"), url: subscriptionURL("https://example.org")))
    #expect(try Data(contentsOf: file) == Data("broken".utf8))
}

@Test func suggestedSubscriptionName() throws {
    let url = try #require(URL(string: "https://example.org/private.yaml"))
    func title(_ headers: [String: String]) -> String? {
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
        return SubscriptionPayload(data: Data(), response: http).title
    }
    let filename = "attachment; filename=\"Example.yaml\""
    #expect(title(["Content-Disposition": filename]) == "Example")
    #expect(title(["Profile-Title": "base64:V2F5bGluZQ==", "Content-Disposition": filename]) == "Wayline")
    #expect(title(["Profile-Title": "https://example.org/path"]) == nil)
    #expect(title([:]) == nil)
}

@Test @MainActor func quickAndCustomSubscriptions() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try #require(subscriptionURL("https://example.org/"))
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { address in
        let http = HTTPURLResponse(url: address, statusCode: 200, httpVersion: nil,
                                   headerFields: ["Profile-Title": "Provider"])
        return SubscriptionPayload(data: Data("rules: [\"MATCH,DIRECT\"]".utf8), response: http)
    }
    let store = SubscriptionStore(repository: files)
    #expect(store.addSource(url))
    #expect(store.selected?.name == "example.org")
    #expect(store.selected?.automatic == true)
    #expect(store.selected?.hours == 12)
    try await settle(store)
    #expect(store.selected?.name == "Provider")
    #expect(store.addSource(url, name: " Work ", automatic: false, hours: 6))
    try await settle(store)
    #expect(store.selected?.name == "Work")
    #expect(store.selected?.nextUpdate == nil)
    #expect(store.selected?.hours == 6)
    #expect(store.addSource(url))
    let id = try #require(store.selectedID)
    store.edit(id) { $0.name = "Home" }
    try await settle(store)
    #expect(try files.load().last?.name == "Home")
}

@Test @MainActor func localCopiesAlongsideLegacySubscription() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = TestSecrets()
    let yaml = Data("rules: [MATCH,DIRECT]".utf8)
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: secrets) { _ in
        SubscriptionPayload(data: yaml)
    }
    // Old metadata has no localFilename and its keychain record has a required URL.
    let id = UUID()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let legacy = """
    {"version":1,"items":[{"id":"\(id)","host":"example.org","name":"Original","artwork":{"link":{}},"automatic":false,"hours":24,"history":[]}]}
    """
    let metadata = root.appending(path: "subscriptions.json")
    try Data(legacy.utf8).write(to: metadata)
    let secret = Data("""
    {"url":"https://example.org/test","key":"\(Data(repeating: 1, count: 32).base64EncodedString())"}
    """.utf8)
    secrets.insert(secret, id: id)
    let store = SubscriptionStore(repository: files)
    try #require(store.selected?.isLocal == false)
    store.refresh(id)
    try await settle(store)
    let oldVersion = try #require(store.selected?.cacheID)
    let source = root.appending(path: "Office.YML")
    try yaml.write(to: source)
    await store.importFiles([source])
    let local = try #require(store.selected)
    try #require(local.isLocal && !local.automatic && local.nextUpdate == nil)
    #expect(local.name == "Office")
    let folder = root.appending(path: local.id.uuidString)
    let version = try #require(local.cacheID)
    let cache = folder.appending(path: "\(version).json")
    let storedBytes = try Data(contentsOf: cache)
    #expect(storedBytes.range(of: yaml) != nil)
    #expect(try !String(contentsOf: metadata, encoding: .utf8).contains(root.path))
    try FileManager.default.removeItem(at: source)
    store.edit(local.id) { $0.name = "Custom" }
    store.reload()
    #expect(store.items.first?.cacheID == oldVersion)
    #expect(try secrets.read(id) == secret)
    store.select(local.id)
    store.refresh(local.id)
    store.refreshDue(at: .distantFuture)
    #expect(store.busy.isEmpty)
    let replacement = root.appending(path: "New.yaml")
    try Data("invalid".utf8).write(to: replacement)
    await store.importFiles([replacement], replacing: local.id)
    #expect(store.selected?.failed == true)
    #expect(store.selected?.localFilename == "Office.YML")
    #expect(try Data(contentsOf: cache) == storedBytes)
    try yaml.write(to: replacement)
    await store.importFiles([replacement], replacing: local.id)
    #expect(store.selected?.history.first?.result == .unchanged)
    try Data("rules: [MATCH,REJECT]".utf8).write(to: replacement)
    await store.importFiles([replacement], replacing: local.id)
    #expect(store.selected?.id == local.id)
    #expect(store.selected?.localFilename == "New.yaml")
    #expect(store.selected?.name == "Custom")
    #expect(store.selected?.cacheID != version)
    #expect(!FileManager.default.fileExists(atPath: cache.path))
    store.remove(local.id)
    #expect(FileManager.default.fileExists(atPath: replacement.path))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(secrets.entries.withLock { Set($0.keys) } == [id])
}

@Test @MainActor func rejectedLocalFilesLeaveNoSecrets() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = TestSecrets()
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: secrets) { _ in
        Issue.record("Unexpected network request")
        throw Subscription.Failure.network
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = SubscriptionStore(repository: files)
    let file = root.appending(path: "large.yaml")
    try Data(repeating: 0, count: 10 * 1024 * 1024 + 1).write(to: file)
    await store.importFiles([file])
    #expect(store.errorMessage == Subscription.Failure.tooLarge.message)
    try Data("invalid".utf8).write(to: file)
    await store.importFiles([file, root.appending(path: "missing.yml"), root, URL(string: "https://example.org/a.yaml")!])
    #expect(store.items.isEmpty)
    #expect(secrets.entries.withLock { $0.isEmpty })
}

private let sourceExample = """
# header
proxies:
  - {name: 東京, type: http, server: example.org, port: 80, password: privateValue, extra: true}
  - name: B # keep
    type: socks5
proxy-groups:
  - name: Fast
    type: select
    proxies: [東京, B]
rules:
  - DOMAIN,example.com,Fast
  - MATCH,DIRECT
rule-providers:
  Ads:
    type: http
    url: https://example.invalid/privateValue
    behavior: domain
dns: {enable: true}
"""

@Test func sourceResourceEdits() throws {
    let doc = try SourceYAML.document(sourceExample, id: UUID(), version: UUID())
    #expect(doc[.nodes].count == 2 && doc[.groups].count == 1 && doc.hasDNS && !doc.hasTUN)
    #expect(!doc.preview.contains("privateValue"))
    let edited = try SourceYAML.applying(.fields(.nodes, 0, ["port": "8888"]), to: sourceExample)
    #expect(edited.contains("# header") && edited.contains("# keep") && edited.contains("privateValue"))
    #expect(try SourceYAML.parse(edited)["proxies"]?[0]?["port"]?.int == 8888)
    let moved = try SourceYAML.applying(.moveRule(1, 0), to: edited)
    #expect(try SourceYAML.parse(moved)["rules"]?[0]?.string == "MATCH,DIRECT")
    let group = try SourceYAML.applying(.fields(.groups, 0, ["proxies": "B\n東京"]), to: moved)
    let provider = try SourceYAML.applying(.fields(.ruleProviders, 0, ["provider":"New", "interval":"300"]), to: group)
    #expect(try SourceYAML.parse(provider)["rule-providers"]?["New"]?["interval"]?.int == 300)
    let added = try SourceYAML.applying(.fields(.rules, nil, ["rule":"MATCH,REJECT"]), to: provider)
    let deleted = try SourceYAML.applying(.delete(.rules, [0,1]), to: added)
    #expect(try SourceYAML.parse(deleted)["rules"]?[0]?.string == "MATCH,REJECT")
    let inline = try SourceYAML.applying(.fragment(.nodes, 0, "{name: A, type: http}"), to: "proxies: [{name: X, type: http}]")
    #expect(inline.contains("A"))
    let fresh = try SourceYAML.applying(.fields(.nodes, nil, ["type":"http","name":"Example"]), to: "rules: ['MATCH,DIRECT']")
    #expect(fresh.contains("Example"))
}

@Test @MainActor func editingPreservesSubscription() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        SubscriptionPayload(data: Data(sourceExample.utf8), userInfo: "upload=100; total=500")
    }
    let store = SubscriptionStore(repository: files)
    try #require(store.addSource(URL(string:"https://example.org")!))
    try await settle(store)
    let source = try #require(store.selected)
    let doc = try await store.document(for: source)
    try #require(store.beginEditing(doc))
    store.refreshDue(at: .distantFuture)
    #expect(store.busy.isEmpty)
    await #expect(throws: SourceIssue.self) { try await store.save(.raw("rules: ["), document: doc) }
    #expect(store.selected?.cacheID == source.cacheID)
    await #expect(throws: SourceIssue.self) { try await store.save(.fields(.nodes, 0, ["port":"8080"]), document: doc) }
    let raw = try SourceYAML.applying(.fields(.nodes, 0, ["port":"8080"]), to: doc.text)
    try await store.save(.raw(raw), document: doc)
    store.endEditing(source.id)
    store.reload()
    let changed = try #require(store.selected)
    #expect(changed.editedSizeKB != nil && changed.history.count == 1 && changed.usage != nil)
    #expect(!store.beginEditing(doc))
    let reopened = try await store.document(for: changed)
    #expect(reopened[.nodes].first?.values["port"] == "8080")
    store.refreshDue(at: .distantFuture)
    try await settle(store)
    let refreshed = try #require(store.selected)
    #expect(refreshed.editedSizeKB == nil)
    let original = try await store.document(for: refreshed)
    #expect(original.text == sourceExample)
}

@Test func editsKeepScalarCommentsAndLineEndings() throws {
    let input = "proxies:\r\n  - name: '东京' # display\r\n    type: http\r\n    port: 80 # port\r\n    future: xyz\r\n"
    let edited = try SourceYAML.applying(.fields(.nodes, 0, ["name":"東京 🐱", "port":"8443"]), to: input)
    #expect(edited.contains("# display\r\n") && edited.contains("8443 # port\r\n") && edited.hasSuffix("future: xyz\r\n"))
    #expect(throws: SourceIssue.self) {
        try SourceYAML.applying(.fields(.nodes, 0, ["port":"65536"]), to: input)
    }
    let raw = try SourceYAML.applying(.raw(input), to: sourceExample)
    #expect(raw == input)
}

@Test @MainActor func localDocumentEditingAndReplacement() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appending(path: "local.yaml")
    try Data(sourceExample.utf8).write(to: source)
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: files)
    await store.importFiles([source])
    let item = try #require(store.selected)
    let doc = try await store.document(for: item)
    try #require(store.beginEditing(doc))
    store.remove(item.id)
    await store.importFiles([source], replacing: item.id)
    #expect(store.selected?.cacheID == item.cacheID)
    let draft = sourceExample + "\n# custom"
    try await store.save(.raw(draft), document: doc)
    store.endEditing(item.id)
    store.reload()
    let edited = try #require(store.selected)
    #expect(try String(contentsOf: source, encoding: .utf8) == sourceExample)
    let saved = try await store.document(for: edited)
    #expect(saved.text == draft)
    let metadata = try String(contentsOf: root.appending(path: "subscriptions.json"), encoding: .utf8)
    #expect(!metadata.contains("privateValue"))
    await store.importFiles([source], replacing: item.id)
    let replaced = try #require(store.selected)
    #expect(replaced.editedSizeKB == nil && replaced.id == item.id)
    let reopened = try await store.document(for: replaced)
    #expect(reopened.text == sourceExample)
    let backup = root.appending(path: item.id.uuidString).appending(path: "edited-baseline.json")
    let baseline = try Data(contentsOf: backup)
    #expect(baseline.range(of: Data("privateValue".utf8)) != nil)
    let cached = root.appending(path: item.id.uuidString).appending(path: "\(saved.version).json")
    try baseline.write(to: cached)
    let preserved = try await files.document(edited)
    #expect(preserved.text == draft)
}

@Test func ruleBlocksAndExactRemoval() throws {
    let source = "rules: ['DOMAIN,x,DIRECT', 'DOMAIN,y,DIRECT', 'DOMAIN,x,DIRECT', 'MATCH,DIRECT']"
    let raw = try SourceYAML.document(source, id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    func save(_ change: SourceChange) throws {
        let doc = try overrides.merge(raw)
        try overrides.apply(change, to: doc)
    }
    try save(.delete(.rules, [0]))
    try save(.rule(nil, "DOMAIN,a,DIRECT", append: false))
    try save(.rule(nil, "DOMAIN,b,DIRECT", append: false))
    try save(.rule(nil, "DOMAIN,c,DIRECT", append: true))
    try save(.rule(nil, "DOMAIN,d,DIRECT", append: true))
    try save(.moveRule(1, 0))
    try save(.moveRule(3, 4))
    #expect(throws: SourceIssue.self) { try save(.moveRule(0, 3)) }
    #expect(throws: SourceIssue.self) { try save(.moveRule(2, 1)) }
    let doc = try overrides.merge(raw)
    #expect(doc[.rules].map(\.yaml) == ["DOMAIN,b,DIRECT", "DOMAIN,a,DIRECT", "DOMAIN,y,DIRECT",
                                      "DOMAIN,d,DIRECT", "DOMAIN,c,DIRECT", "MATCH,DIRECT"])
    #expect(doc[.rules].map(\.origin) == [.prepend, .prepend, .original, .append, .append, .fallback])
    #expect(doc.removedCount == 1)
    try save(.rule(0, "DOMAIN,new,DIRECT", append: true))
    try save(.restore(.rules, [0]))
    let restored = try overrides.merge(raw)
    #expect(restored[.rules].filter { $0.yaml == "DOMAIN,x,DIRECT" }.count == 2)
    #expect(restored[.rules].dropLast().last?.yaml == "DOMAIN,new,DIRECT")
    let noMatch = try SourceYAML.document("rules: ['DOMAIN,z,DIRECT']", id: raw.id, version: UUID())
    #expect(try overrides.merge(noMatch)[.rules].last?.yaml == "DOMAIN,new,DIRECT")
}

@Test @MainActor func plainOverridesSurviveRefresh() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = TestSecrets()
    func files(_ text: String) -> SubscriptionFiles {
        SubscriptionFiles(data: root, subscriptions: root, secrets: secrets) { _ in
            SubscriptionPayload(data: Data(text.utf8))
        }
    }
    let repo = files(sourceExample)
    let store = SubscriptionStore(repository: repo)
    try #require(store.addSource(URL(string: "https://example.org")!))
    try await settle(store)
    let item = try #require(store.selected)
    let dir = root.appending(path: item.id.uuidString)
    let path = dir.appending(path: "overrides.json")
    let source = dir.appending(path: "\(try #require(item.cacheID)).yaml")
    let bytes = try Data(contentsOf: source)
    let metadata = try Data(contentsOf: root.appending(path: "subscriptions.json"))
    let doc = try await store.document(for: item)
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try #require(store.beginEditing(doc))
    await #expect(throws: SourceIssue.self) { try await store.save(.delete(.nodes, [0]), document: doc) }
    await #expect(throws: SourceIssue.self) {
        try await store.save(.fields(.nodes, nil, ["name":"Fast", "type":"http", "server":"example.org", "port":"80"]), document: doc)
    }
    try await store.save(.fragment(.nodes, nil, "{name: Local, type: http, server: example.org, port: 80, password: localSecret}"), document: doc)
    store.endEditing(item.id)
    #expect(!store.beginEditing(doc))
    let stored = try Data(contentsOf: path)
    #expect(stored.range(of: Data("localSecret".utf8)) != nil)
    #expect(try Data(contentsOf: source) == bytes)
    #expect(try Data(contentsOf: root.appending(path: "subscriptions.json")) == metadata)
    let saved = try await repo.document(item)
    #expect(saved.text == sourceExample && !saved.mergedPreview.contains("localSecret"))
    #expect(saved[.nodes].last?.values["password"] == "localSecret")
    let refreshedStore = SubscriptionStore(repository: files(sourceExample.replacingOccurrences(of: "privateValue", with: "updated")))
    refreshedStore.refreshDue(at: .distantFuture)
    try await settle(refreshedStore)
    let latest = try #require(refreshedStore.selected)
    let updated = try await repo.document(latest)
    #expect(updated.version != doc.version && updated.addedCount == 1)
    #expect(updated[.nodes].first?.values["password"] == "updated")
    #expect(try Data(contentsOf: path) == stored)
    try await repo.saveOverrides(.enable(false), document: updated)
    let disabled = try await repo.document(latest)
    #expect(!disabled.enabled && disabled[.nodes].count == 2 && disabled.mergedText == disabled.text)
    await #expect(throws: SourceIssue.self) { try await repo.saveOverrides(.clear, document: updated) }
    try await repo.saveOverrides(.enable(true), document: disabled)
    let active = try await repo.document(latest)
    #expect(active[.nodes].count == 3)
    try await repo.saveOverrides(.clear, document: active)
    let clear = try await repo.document(latest)
    #expect(clear.overrideYAML.isEmpty && clear.mergedText == clear.text)
    try Data([1, 2, 3]).write(to: path)
    let damaged = try await repo.document(latest)
    #expect(damaged.damagedOverrides && damaged.mergeBlocked && damaged.text == clear.text)
    await #expect(throws: SourceIssue.self) { try await repo.saveOverrides(.enable(false), document: damaged) }
    await #expect(throws: SourceIssue.self) { try await repo.prepareEdit(.raw(sourceExample), document: damaged, for: latest) }
    await #expect(throws: SourceIssue.self) { try await repo.saveOverrides(.clear, document: clear) }
    #expect(try Data(contentsOf: path) == Data([1, 2, 3]))
    let restored = try await repo.saveOverrides(.clear, document: damaged)
    #expect(!restored.damagedOverrides && restored.text == clear.text)
    let backup = try #require(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .first { $0.lastPathComponent.hasPrefix("damaged-") })
    #expect(try Data(contentsOf: backup) == Data([1, 2, 3]))
    #expect(try await repo.document(latest).overrideDigest == nil)
}

@Test @MainActor func localOverrideReferencesAndConflicts() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "input.yaml")
    try Data(sourceExample.utf8).write(to: file)
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: repo)
    await store.importFiles([file])
    let item = try #require(store.selected)
    func save(_ change: SourceChange) async throws {
        let snapshot = try await repo.document(try #require(store.selected))
        try await repo.saveOverrides(change, document: snapshot)
    }
    try await save(.delete(.ruleProviders, [0]))
    try await save(.fields(.ruleProviders, nil, ["provider":"Other", "type":"http", "behavior":"domain", "url":"https://example.org/rules"]))
    try await save(.fields(.nodes, nil, ["name":"Local", "type":"http", "server":"example.org", "port":"80"]))
    try await save(.fields(.groups, nil, ["name":"Custom", "type":"select", "proxies":"Local"]))
    try await save(.rule(nil, "RULE-SET,Other,Custom", append: true))
    try await save(.fields(.nodes, 2, ["name":"New"]))
    try await save(.fields(.ruleProviders, 0, ["provider":"NewSet"]))
    let doc = try await repo.document(item)
    #expect(doc[.groups].last?.values["proxies"] == "New")
    #expect(doc[.rules][1].yaml == "RULE-SET,NewSet,Custom")
    #expect(doc.text == sourceExample && doc.removedCount == 1)
    await #expect(throws: SourceIssue.self) { try await save(.delete(.nodes, [2])) }
    try Data("proxies: [{name: New, type: http}]\nrules: ['MATCH,DIRECT']".utf8).write(to: file)
    await store.importFiles([file], replacing: item.id)
    let current = try #require(store.selected)
    let updated = try await repo.document(current)
    #expect(updated[.nodes].count == 1 && updated.conflicts[.nodes]?.count == 1)
    #expect(updated.removed[.ruleProviders]?.first?.title == "Ads")
    try await save(.fields(.nodes, -1, ["name":"Renamed"]))
    try await save(.restore(.ruleProviders, [0]))
    let resolved = try await repo.document(current)
    #expect(resolved[.groups].last?.values["proxies"] == "Renamed")
    #expect(resolved.conflicts.isEmpty && resolved.removedCount == 0 && resolved[.nodes].count == 2)
}

@Test func removeRestoreAndMixedBatch() throws {
    let source = """
    proxies: [{name: A, type: http}, {name: AA, type: http}]
    proxy-groups: [{name: G, type: select, proxies: [DIRECT]}]
    rule-providers: {P: {type: inline, behavior: domain, payload: []}}
    rules: ['MATCH,DIRECT']
    """
    let raw = try SourceYAML.document(source, id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    func change(_ edit: SourceChange) throws {
        let doc = try overrides.merge(raw)
        try overrides.apply(edit, to: doc)
    }
    try change(.fragment(.nodes, nil, "{name: Copy, type: http, server: example.org, port: 8080, extra: {a: true}}"))
    try change(.fields(.nodes, 2, ["port":"80"]))
    #expect(try overrides.merge(raw)[.nodes][2].yaml.contains("extra"))
    try change(.delete(.nodes, [0,2]))
    try change(.delete(.groups, [0]))
    try change(.delete(.ruleProviders, [0]))
    let filtered = try overrides.merge(raw)
    #expect(filtered[.nodes].map(\.title) == ["AA"] && filtered[.groups].isEmpty && filtered[.ruleProviders].isEmpty)
    #expect(filtered.addedCount == 0 && filtered.removedCount == 3)
    let newer = try SourceYAML.document(source.replacingOccurrences(of: "name: A,", with: "name: a,"),
                                        id: raw.id, version: UUID())
    #expect(try overrides.merge(newer)[.nodes].map(\.title) == ["a", "AA"])
    for kind in [ResourceKind.nodes, .groups, .ruleProviders] { try change(.restore(kind, [0])) }
    #expect(try overrides.merge(raw).mergedText == source)
}

@Test func missingCustomReferenceAndEarlyFallback() throws {
    let raw = try SourceYAML.document("rules: ['MATCH,DIRECT', 'DOMAIN,x,DIRECT']", id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    let change = SourceChange.rule(nil, "DOMAIN,a,Missing", append: true)
    #expect(throws: SourceIssue.self) { try overrides.apply(change, to: raw) }
    let previous = try SourceYAML.document("proxies: [{name: Missing, type: http}]", id: raw.id, version: UUID())
    try overrides.apply(change, to: previous)
    let result = try overrides.merge(raw)
    #expect(result[.rules].map(\.yaml) == ["DOMAIN,a,Missing", "MATCH,DIRECT", "DOMAIN,x,DIRECT"])
    #expect(result.notices.count == 2)
}

@Test func upstreamCanIntroduceReferencesToExclusions() throws {
    let source = "proxies: [{name: Old, type: http}]"
    let raw = try SourceYAML.document(source, id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    try overrides.apply(.delete(.nodes, [0]), to: raw)
    let latest = try SourceYAML.document(source + "\nrules: ['MATCH,Old']", id: raw.id, version: UUID())
    let result = try overrides.merge(latest)
    #expect(result.notices.first?.contains("已移除") == true)
    #expect(result[.nodes].isEmpty)
    try overrides.apply(.restore(.nodes, [0]), to: result)
    #expect(try overrides.merge(latest).notices.isEmpty)
}

@Test @MainActor func largeRuleSource() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let yaml = "rules:\n" + (0..<10000).map { "  - DOMAIN-SUFFIX,site\($0).example,DIRECT\n" }.joined() + "  - MATCH,DIRECT"
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        SubscriptionPayload(data: Data(yaml.utf8))
    }
    let store = SubscriptionStore(repository: repo)
    try #require(store.addSource(URL(string: "https://example.org")!))
    try await settle(store)
    let item = try #require(store.selected)
    var doc = try await store.document(for: item)
    for change in [SourceChange.rule(nil, "DOMAIN,a.example,DIRECT", append: false),
                   .rule(nil, "DOMAIN,b.example,DIRECT", append: true),
                   .rule(nil, "DOMAIN,c.example,DIRECT", append: true),
                   .moveRule(10002, 10001)] {
        try #require(store.beginEditing(doc))
        try await store.save(change, document: doc)
        store.endEditing(item.id)
        doc = try await store.document(for: item)
        #expect(doc.revision == store.revisions[item.id])
    }
    let listing = try await SourceListing.make(doc, kind: .rules, scope: .all, type: "", query: "")
    #expect(listing.blocks.map(\.origin) == [.prepend, .original, .append, .fallback])
    #expect(listing.blocks.map(\.rows.count) == [1, 10000, 2, 1])
    let found = try await SourceListing.make(doc, kind: .rules, scope: .all, type: "DOMAIN-SUFFIX", query: "SITE9999.")
    #expect(found.rows.map(\.id) == [10000])
    let tail = try await SourceListing.make(doc, kind: .rules, scope: .append, type: "", query: "")
    #expect(tail.rows.map(\.id) == [10001, 10002])
    let reloaded = try await store.document(for: item)
    #expect(reloaded.mergedText == doc.mergedText)
    #expect(doc[.rules][10001].yaml == "DOMAIN,c.example,DIRECT")
    #expect(doc[.rules].last?.origin == .fallback)
}

@Test func ruleSectionsKeepContiguousOrder() async throws {
    let yaml = "rules: ['DOMAIN,a,DIRECT', 'MATCH,DIRECT', 'DOMAIN,b,DIRECT', 'FINAL,REJECT']"
    let raw = try SourceYAML.document(yaml, id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    let doc = try overrides.merge(raw)
    let listing = try await SourceListing.make(doc, kind: .rules, scope: .all, type: "", query: "")
    #expect(listing.blocks.map(\.origin) == [.original, .fallback, .original, .fallback])
    #expect(Set(listing.blocks.map(\.id)).count == 4)
    #expect(listing.blocks.flatMap { $0.rows.map(\.id) } == [0, 1, 2, 3])
    try overrides.apply(.delete(.rules, [0]), to: doc)
    let updated = try overrides.merge(raw)
    let removed = try await SourceListing.make(updated, kind: .rules, scope: .removed, type: "", query: "")
    #expect(removed.blocks.isEmpty && removed.rows.count == 1)
    let empty = try await SourceListing.make(updated, kind: .rules, scope: .original, type: "", query: "no-match")
    #expect(empty.blocks.isEmpty && empty.rows.isEmpty)
}

@Test @MainActor func rejectCyclesOnRestoreAndRawEdit() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "input.yaml")
    let original = "proxies: [{name: A, type: http, server: example.org, port: 80, dialer-proxy: G}]\nrules: ['MATCH,DIRECT']"
    let changed = original + "\nproxy-groups: [{name: G, type: select, proxies: [A]}]"
    try Data(original.utf8).write(to: file)
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: repo)
    await store.importFiles([file])
    let item = try #require(store.selected)
    let snapshot = try await repo.document(item)
    let hidden = try await repo.saveOverrides(.delete(.nodes, [0]), document: snapshot)
    await #expect(throws: SourceIssue.self) {
        try await repo.prepareEdit(.raw(changed), document: hidden, for: item)
    }
    try Data(changed.utf8).write(to: file)
    await store.importFiles([file], replacing: item.id)
    let refreshed = try #require(store.selected)
    let before = try await repo.document(refreshed)
    // The prior exclusion repaired the source. Do not publish an update that breaks it.
    #expect(refreshed.failed && before.text == original && before.removedCount == 1)
    #expect(!before.mergeBlocked)
    let selfCycle = original.replacingOccurrences(of: "dialer-proxy: G", with: "dialer-proxy: A")
    try Data(selfCycle.utf8).write(to: file)
    await store.importFiles([file], replacing: item.id)
    let repairedItem = try #require(store.selected)
    let repaired = try await repo.document(repairedItem)
    #expect(repaired.text == selfCycle && !repaired.mergeBlocked)
    await #expect(throws: SourceIssue.self) {
        try await repo.saveOverrides(.restore(.nodes, [0]), document: repaired)
    }
    let after = try await repo.document(repairedItem)
    #expect(after.text == repaired.text && after.overrideDigest == repaired.overrideDigest)
    let disabled = try await repo.saveOverrides(.enable(false), document: after)
    #expect(!disabled.enabled && disabled.mergeBlocked)
    let active = try await repo.saveOverrides(.enable(true), document: disabled)
    let cleared = try await repo.saveOverrides(.clear, document: active)
    #expect(cleared.removedCount == 0 && cleared.mergeBlocked && cleared.text == selfCycle)
}

@Test @MainActor func plainGroupSurvivesMissingMember() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "input.yaml")
    let original = "proxies: [{name: A, type: http, server: example.org, port: 80}]\nrules: ['MATCH,DIRECT']"
    try Data(original.utf8).write(to: file)
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: repo)
    await store.importFiles([file])
    let item = try #require(store.selected)
    let snapshot = try await repo.document(item)
    let group = "{name: Auto, type: url-test, proxies: [A], tolerance: 40, url: 'https://example.org/check'}"
    let saved = try await repo.saveOverrides(.fragment(.groups, nil, group), document: snapshot)
    #expect(saved.text == original && saved.addedCount == 1 && !saved.mergeBlocked)
    let data = try Data(contentsOf: root.appending(path:item.id.uuidString).appending(path:"overrides.json"))
    #expect(data.range(of: Data("example.org".utf8)) != nil)
    try Data("rules: ['MATCH,DIRECT']".utf8).write(to: file)
    await store.importFiles([file], replacing: item.id)
    let missing = try await repo.document(try #require(store.selected))
    #expect(missing.mergeBlocked && missing.overrideDigest == saved.overrideDigest && missing.addedCount == 1)
    await #expect(throws: SourceIssue.self) {
        try await repo.saveOverrides(.fields(.groups, 0, ["proxies":"Unknown"]), document: missing)
    }
    try Data(original.utf8).write(to: file)
    await store.importFiles([file], replacing: item.id)
    let restored = try await repo.document(try #require(store.selected))
    #expect(restored.mergedText == saved.mergedText && restored.overrideDigest == saved.overrideDigest)
}

@Test @MainActor func plainProviderPreservesSourceAndFailedDraft() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "example.yaml")
    let yaml = "rules: ['MATCH,DIRECT']"
    try Data(yaml.utf8).write(to: file)
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: repo)
    await store.importFiles([file])
    let item = try #require(store.selected)
    let raw = try await repo.document(item)
    let directory = root.appending(path: item.id.uuidString)
    let cache = directory.appending(path: raw.version.uuidString + ".json")
    let source = try Data(contentsOf: cache)
    let fields = ["provider":"Local", "type":"http", "behavior":"domain", "url":"https://example.org/fixture-path",
                  "header":NodeHeader.field([.init(name:"X-Example", value:"example-header-value")]),
                  "payload":"fixture.example"]
    let saved = try await repo.saveOverrides(.fields(.ruleProviders, nil, fields), document: raw)
    let path = directory.appending(path: "overrides.json")
    let bytes = try Data(contentsOf: path)
    for fixture in ["fixture-path","example-header-value","fixture.example"] {
        #expect(bytes.range(of: Data(fixture.utf8)) != nil && !saved.mergedPreview.contains(fixture))
    }
    await #expect(throws: SourceIssue.self) {
        try await repo.saveOverrides(.fields(.ruleProviders, 0, ["payload":"example..org"]), document: saved)
    }
    #expect(try Data(contentsOf: path) == bytes && Data(contentsOf: cache) == source)
    let reloaded = try await repo.document(item)
    #expect(reloaded.text == yaml && reloaded.mergedText == saved.mergedText)
    let updated = try await repo.saveOverrides(.fields(.ruleProviders, 0, ["type":"inline","payload":"first.example"]), document: reloaded)
    #expect(!updated.mergedText.contains("fixture-path") && !updated.mergedText.contains("example-header-value"))
    #expect(try Data(contentsOf: cache) == source)
}

@Test @MainActor func staleWriterCannotRepublishDeletedCache() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "sample.yaml")
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let first = SubscriptionStore(repository: repo)
    try Data("rules: ['MATCH,DIRECT']".utf8).write(to: file)
    await first.importFiles([file])
    let item = try #require(first.selected)
    let second = SubscriptionStore(repository: repo)
    let stale = try await second.document(for: item)
    try Data("rules: ['MATCH,REJECT']".utf8).write(to: file)
    await first.importFiles([file], replacing: item.id)
    let latest = try #require(first.selected)
    #expect(latest.cacheID != item.cacheID)
    await #expect(throws: SourceIssue.stale) { try await repo.saveOverrides(.clear, document: stale) }
    second.edit(item.id) { $0.name = "Old" }
    #expect(second.loadFailed)
    second.remove(item.id)
    #expect(try repo.load() == [latest])
    #expect(try await repo.document(latest).text == "rules: ['MATCH,REJECT']")
    #expect(throws: Subscription.Failure.storage) { try repo.withWriter { try repo.withWriter {} } }
    second.reload()
    #expect(second.items == [latest])
}

@Test @MainActor func refreshKeepsValidSourceButPublishesOverrideProblems() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = Mutex("proxies: [{name: Base, type: http}]\nrules: ['MATCH,DIRECT']")
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { url in
        SubscriptionPayload(data: Data(input.withLock { $0 }.utf8), response:
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Profile-Title":"mock-secret"]))
    }
    let store = SubscriptionStore(repository: repo)
    let address = try #require(subscriptionURL("https://example.org/mock-secret?key=other-token"))
    #expect(!store.addSource(address, name: "other-token"))
    try #require(store.addSource(address))
    try await settle(store)
    let item = try #require(store.selected)
    #expect(item.name == "example.org")
    store.edit(item.id) { $0.name = "other-token" }
    #expect(store.selected?.name == "example.org")
    let raw = try await repo.document(item)
    let local = try await repo.saveOverrides(.fragment(.nodes, nil,
        "{name: Custom, type: http, server: example.org, port: 80, dialer-proxy: Base}"), document: raw)
    for text in ["rules: [MATCH,DIRECT]", "rules: ['MATCH,Missing']",
                 "proxies: [{name: A, type: http, dialer-proxy: Missing}]"] {
        input.withLock { $0 = text }
        store.refresh(item.id)
        try await settle(store)
        #expect(store.selected?.cacheID == item.cacheID && store.selected?.failed == true)
    }
    await #expect(throws: SourceIssue.self) {
        try await repo.prepareEdit(.raw("rules: ['MATCH,Missing']"), document: local, for: item)
    }
    await #expect(throws: SourceIssue.self) {
        try await repo.prepareEdit(.raw(raw.text.replacingOccurrences(of: "Base", with: "New")), document: local, for: item)
    }
    input.withLock { $0 = "rules: ['MATCH,DIRECT']" }
    store.refresh(item.id)
    try await settle(store)
    let updated = try #require(store.selected)
    #expect(!updated.failed && updated.cacheID != item.cacheID)
    let broken = try await repo.document(updated)
    #expect(broken.mergeBlocked && broken.addedCount == 1 && broken.overrideDigest == local.overrideDigest)
    let fixed = try await repo.saveOverrides(.fields(.nodes, 0, ["dialer-proxy":"DIRECT"]), document: broken)
    #expect(!fixed.mergeBlocked)
    input.withLock { $0 = "proxies: [{name: Exit, type: http}]" }
    store.refresh(item.id)
    try await settle(store)
    input.withLock { $0 = "proxy-groups: [{name: Exit, type: select, proxies: [DIRECT]}]" }
    store.refresh(item.id)
    try await settle(store)
    #expect(store.selected?.targetKindChanged == true)
}

@Test func sourceDiagnosticsAndExactReferenceRoles() throws {
    func inspect(_ text: String) throws -> SourceDocument {
        try SourceOverrides().merge(SourceYAML.document(text, id: UUID(), version: UUID()))
    }
    for text in ["proxies: [{name: A, type: http}, {name: A, type: ss}]",
                 "proxies: [{name: DIRECT, type: http}]", "proxies: [{name: GLOBAL, type: http}]",
                 "dns: {nameserver: ['https://example.org/dns-query#Missing']}"] {
        let doc = try inspect(text)
        #expect(doc.mergeBlocked && doc.mergedText.isEmpty && !doc.notices.isEmpty)
    }
    let text = "proxies: [{name: A, type: http}]\ndns: {nameserver: ['https://example.org/dns-query#A&h3']}"
    for name in ["h3", "skip-cert-verify", "RULES", "B&C", "k=v"] {
        #expect(throws: SourceIssue.self) { try SourceYAML.applying(.fields(.nodes, 0, ["name": name]), to: text) }
    }
    let patched = try SourceYAML.applying(.fields(.nodes, 0, ["name": "New"]), to: text)
    #expect(patched.contains("#New&h3"))
    #expect(try inspect(patched).usages(of: .nodes, indices: [0]).count == 1)
}

@Test func removedOriginalStillReservesNamesAndDisabledState() throws {
    let text = "proxies: [{name: A, type: http}]\nrule-providers: {Ads: {type: inline, behavior: domain, payload: [example.org]}}"
    let raw = try SourceYAML.document(text, id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    try overrides.apply(.delete(.nodes, [0]), to: raw)
    try overrides.apply(.delete(.ruleProviders, [0]), to: overrides.merge(raw))
    let hidden = try overrides.merge(raw)
    for change in [SourceChange.fragment(.nodes, nil, "{name: A, type: http, server: example.org, port: 80}"),
                   .fragment(.groups, nil, "{name: A, type: select, proxies: [DIRECT]}"),
                   .fragment(.ruleProviders, nil, "Ads: {type: inline, behavior: domain, payload: [example.org]}")] {
        #expect(throws: SourceIssue.self) { try overrides.apply(change, to: hidden) }
    }
    try overrides.apply(.enable(false), to: hidden)
    let disabled = try overrides.merge(raw)
    #expect(disabled.removed[.nodes]?.first?.yaml.isEmpty == false)
    #expect(disabled.removed[.ruleProviders]?.first?.detail != "原始资源已不存在")
}

@Test func maskedSourceFieldsAndUnknownProtocolPreservation() async throws {
    let text = """
    auth: &pw ExampleCredential
    proxies: [{name: *pw, type: 'https://example.org/private', port: 'https://example.org/private', password: *pw}]
    rules: ['MATCH,ExampleCredential']
    """
    let raw = try SourceYAML.document(text, id: UUID(), version: UUID())
    #expect(!raw.preview.contains("ExampleCredential") && !raw.preview.contains("private"))
    #expect(raw[.nodes][0].title == "••••" && raw[.rules][0].title == "••••")
    #expect(!raw[.nodes][0].detail.contains("private"))
    let listing = try await SourceListing.make(raw, kind: .nodes, scope: .all, type: "", query: "")
    #expect(listing.types == ["未知"])
    let source = try SourceYAML.document("proxies: [{name: A, type: future, server: original}]", id: UUID(), version: UUID())
    var overrides = SourceOverrides()
    try overrides.apply(.fragment(.nodes, nil, "{name: Copy, type: future, server: original}"), to: source)
    let saved = try overrides.merge(source)
    #expect(throws: SourceIssue.self) { try overrides.apply(.fields(.nodes, 1, ["server":"edited"]), to: saved) }
    try overrides.apply(.fields(.nodes, 1, ["name":"Renamed"]), to: saved)
}

@Test @MainActor func editedSizeAndBoundedHistory() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "sample.yaml")
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        throw Subscription.Failure.network
    }
    let store = SubscriptionStore(repository: repo)
    try Data("rules: ['MATCH,DIRECT']".utf8).write(to: file)
    await store.importFiles([file])
    let item = try #require(store.selected)
    let doc = try await store.document(for: item)
    let edited = doc.text + "\n#" + String(repeating: "x", count: 3500)
    try #require(store.beginEditing(doc))
    try await store.save(.raw(edited), document: doc)
    store.endEditing(item.id)
    try Data(edited.utf8).write(to: file)
    await store.importFiles([file], replacing: item.id)
    var copy = try #require(store.selected)
    #expect(copy.editedSizeKB == nil && copy.sizeKB == 4 && copy.history.first?.sizeKB == 4)
    copy.history.insert(contentsOf: (0..<105).map { _ in .init(.now, automatic: true, result: .timeout) }, at: 0)
    let latest = copy.history.first?.id
    copy.limitHistory()
    #expect(copy.history.count == 100 && copy.sizeKB == 4 && copy.history.first?.id == latest)
}

@Test func suspendedAdditionWithExcludedOriginalKeepsCustomUsages() throws {
    let original = try SourceYAML.document("proxies: [{name: A, type: http}]", id: UUID(), version: UUID())
    let absent = try SourceYAML.document("rules: ['MATCH,DIRECT']", id: original.id, version: UUID())
    var overrides = SourceOverrides()
    try overrides.apply(.delete(.nodes, [0]), to: original)
    try overrides.apply(.fragment(.nodes, nil, "{name: A, type: http, server: example.org, port: 80}"),
                        to: overrides.merge(absent))
    try overrides.apply(.rule(nil, "DOMAIN,A,A", append: true), to: overrides.merge(absent))
    let conflict = try overrides.merge(original)
    let row = try #require(conflict.conflicts[.nodes]?.first)
    #expect(conflict.mergeBlocked && conflict.usages(of: .nodes, indices: [row.id]).count == 1)
    #expect(throws: SourceIssue.self) { try overrides.apply(.delete(.nodes, [row.id]), to: conflict) }
    try overrides.apply(.fields(.nodes, row.id, ["name":"Replacement"]), to: conflict)
    let fixed = try overrides.merge(original)
    #expect(!fixed.mergeBlocked && fixed[.rules].first?.yaml == "DOMAIN,A,Replacement")
}

@Test func proxyProviderEncryptedUpdateRollbackAndRepair() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = TestSecrets()
    let repo = SubscriptionFiles(data:root, subscriptions:root, secrets:secrets) { _ in
        throw Subscription.Failure.network
    }
    try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true)
    let input = root.appending(path:"test.yaml")
    let valid = "proxy-providers: {P: {type: http, url: https://example.invalid/feed}}"
    try Data(valid.utf8).write(to:input)
    var item = Subscription(localFile:input)
    let version = UUID()
    let result = try await repo.importFile(input, for:item)
    try repo.writeCache(try #require(result.content), for:item.id, version:version)
    item.cacheID = version
    try repo.save([item])
    let raw = try await repo.document(item)
    let group = try await repo.saveOverrides(.fragment(.groups,nil,"{name: Test, type: select, use: [P]}"), document:raw)
    let saved = try await repo.saveOverrides(.fragment(.proxyProviders,nil,"Local: {type: file, path: input}"),document:group)
    let invalid = "proxy-providers: {P: {type: inline, payload: []}}"
    try Data(invalid.utf8).write(to:input)
    await #expect(throws: Subscription.Failure.invalid) { try await repo.importFile(input,for:item) }
    await #expect(throws: SourceIssue.self) { try await repo.prepareEdit(.raw("rules: ['MATCH,DIRECT']"),document:saved,for:item) }
    let previous = try await repo.document(item)
    #expect(previous.text == valid && previous.proxyProviderNames == ["P","Local"])
    let folder = root.appending(path:item.id.uuidString)
    let file = folder.appending(path:"overrides.json")
    var bytes = try Data(contentsOf:file)
    bytes[0] ^= 1
    try bytes.write(to:file)
    let damaged = try await repo.document(item)
    #expect(damaged.damagedOverrides && damaged.text == valid && damaged.mergeBlocked)
    let reset = try await repo.saveOverrides(.clear,document:damaged)
    #expect(reset.proxyProviderNames == ["P"] && !reset.mergeBlocked)
    let retained = try #require(try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        .first { $0.lastPathComponent.hasPrefix("damaged-") })
    #expect(try Data(contentsOf:retained) == bytes)
}

@Test func poolRefreshChecksOverrideDigestAtPublication() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let secrets = TestSecrets()
    let input = Mutex("proxy-providers: {P: {type: file, path: providers/list}}")
    func makeFiles() -> SubscriptionFiles {
        SubscriptionFiles(data:root, subscriptions:root, secrets:secrets) { _ in
            SubscriptionPayload(data: Data(input.withLock { $0 }.utf8))
        }
    }
    let repo = makeFiles(), other = makeFiles()
    var item = Subscription(name:"Isolated", host:"example.invalid", automatic:false)
    try repo.register(item.id, url: try #require(URL(string:"https://example.invalid/source")))
    let initial = await repo.fetch(item)
    let version = UUID()
    try repo.writeCache(try #require(initial.content), for:item.id, version:version)
    item.cacheID = version
    try repo.save([item])

    input.withLock { $0 = "rules: ['MATCH,DIRECT']" }
    let response = await repo.fetch(item)
    let revision = try #require(response.baseRevision)
    let first = try await other.document(item)
    let applied = try await other.saveOverrides(.fragment(.groups,nil,"{name: G, type: select, use: [P]}"), document:first)
    var next = item
    next.cacheID = UUID()
    #expect(throws: SourceIssue.stale) { try repo.save([next], replacing:[item], checking:revision) }
    #expect(try repo.load() == [item])
    let intact = try await repo.document(item)
    #expect(!intact.mergeBlocked && intact.overrideDigest == applied.overrideDigest)

    let fresh = await repo.fetch(item)
    try repo.writeCache(try #require(fresh.content), for:item.id, version:try #require(next.cacheID))
    let freshRevision = try #require(fresh.baseRevision)
    try repo.save([next], replacing:[item], checking:freshRevision)
    let missing = try await other.document(next)
    #expect(missing.mergeBlocked && missing[.groups].first?.values["use"] == "P")
    let repaired = try await other.saveOverrides(.fragment(.proxyProviders,nil,"P: {type: file, path: providers/list}"), document:missing)
    #expect(!repaired.mergeBlocked && repaired[.proxyProviders].first?.providerUseCount == 1)
    input.withLock { $0 = "proxy-providers: {P: {type: inline, payload: []}}" }
    let bad = await repo.fetch(next)
    #expect(bad.content == nil && bad.result == .failed(.invalid))
    input.withLock { $0 = "proxy-providers: {P: {type: file, path: upstream}}" }
    let returnOfP = await repo.fetch(next)
    var newest = next
    let lastVersion = UUID()
    newest.cacheID = lastVersion
    try repo.writeCache(try #require(returnOfP.content), for:item.id, version:lastVersion)
    let latestRevision = try #require(returnOfP.baseRevision)
    try repo.save([newest], replacing:[next], checking:latestRevision)
    let paused = try await repo.document(newest)
    let local = try #require(paused.conflicts[.proxyProviders]?.first)
    #expect(paused.mergeBlocked && !paused.usages(of:.proxyProviders, indices:[local.id]).isEmpty)
    let edited = try await repo.saveOverrides(.fields(.proxyProviders,local.id,["path":"updated"]),document:paused)
    let merged = try await repo.saveOverrides(.fields(.proxyProviders,local.id,["provider":"Local"]),document:edited)
    #expect(!merged.mergeBlocked && merged[.groups].first?.values["use"] == "Local")
    #expect(merged[.proxyProviders].last?.values["path"] == "updated")
    #expect(merged[.proxyProviders].first?.values["path"] == "upstream")
}

@Test @MainActor func pausedGroupProtectsRawMembersAfterRefresh() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = Mutex("proxies: [{name: Base, type: http}]")
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        SubscriptionPayload(data: Data(input.withLock { $0 }.utf8))
    }
    let store = SubscriptionStore(repository: repo)
    try #require(store.addSource(URL(string:"https://example.invalid/test")!))
    try await settle(store)
    let item = try #require(store.selected)
    let doc = try await repo.document(item)
    try await repo.saveOverrides(.fragment(.groups,nil,"{name: G, type: select, proxies: [Base]}"),document:doc)
    input.withLock { $0 = "proxies: [{name: Base, type: http}, {name: G, type: http}]" }
    store.refresh(item.id)
    try await settle(store)
    let updated = try #require(store.selected)
    let conflict = try await repo.document(updated)
    #expect(conflict.conflicts[.groups]?.count == 1)
    await #expect(throws: SourceIssue.self) {
        try await repo.prepareEdit(.raw("proxies: [{name: G, type: http}]"),document:conflict,for:updated)
    }
    _ = try await repo.prepareEdit(.raw(conflict.text + "\n# keep"),document:conflict,for:updated)
}

@Test func backupDoesNotMixConcurrentSourceVersionsOrExportUnsafeTitles() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = TestSecrets()
    let files = MaintenanceFiles(root: root, secrets: keys)
    let repo = SubscriptionFiles(data: root.appending(path:"Data"), subscriptions: root.appending(path:"Subscriptions"), secrets: keys) { _ in
        throw Subscription.Failure.network
    }
    try repo.withWriter {
        #expect(throws: Subscription.Failure.storage) {
            try files.snapshot(AppSettings(),state:nil,login:nil,includeSources:true)
        }
        _ = try files.snapshot(AppSettings(),state:nil,login:nil,includeSources:false)
    }
    let item = Subscription(name:"syntheticBareKey", host:"example.invalid")
    try repo.register(item.id, url: URL(string:"https://example.invalid/?syntheticBareKey")!)
    let entry = try ArchivedSource(item:item,secret:keys.read(item.id),cache:nil,overrides:nil,baseline:nil)
    #expect(throws: (any Error).self) { try entry.validate() }
}

@Test @MainActor func localOwnershipAndSharedSources() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = TestSecrets()
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: keys) { _ in throw Subscription.Failure.network }
    let store = SubscriptionStore(repository: files)
    func current() async throws -> SourceDocument {
        let item = try #require(store.selected)
        return try await store.document(for: item)
    }
    func edit(_ change: SourceChange) async throws {
        let doc = try await current()
        try #require(store.beginEditing(doc))
        defer { store.endEditing(doc.id) }
        try await store.save(change, document: doc)
    }
    await store.createLocal(name: "North")
    try #require(store.errorMessage == nil)
    try await edit(.fragment(.nodes, nil, "{name: US-01, type: http, server: example.invalid, port: 80}"))
    let before = try await current()
    #expect(store.selected?.createdLocally == true && store.selected?.localFilename == nil)
    let id = ConfigurationCatalog(before, label: "North").nodes.first?.id
    try await edit(.fields(.nodes, 0, ["name":"US-02"]))
    try await edit(.fragment(.ruleProviders, nil, "{AI: {type: inline, behavior: domain, payload: [example.invalid]}}"))
    let after = try await current()
    let source = ConfigurationCatalog(after, label: "North")
    #expect(id != nil && source.nodes.first?.id == id)
    #expect(after.text.contains("US-02") && after.addedCount == 0 && after.local)
    await store.createLocal(name: "Work")
    var links = ConfigurationLinks()
    links.defaults.nodes.insert(source.id)
    try await edit(.links(links))
    var options = MemberSettings(type: "select")
    options.followDefaults = true
    try await edit(.localGroup(nil, "{name: US, type: select, filter: US}", options))
    let choices = ConfigurationCatalog.ruleOptions(try await current(), sources: [source], personal: nil)
    try await edit(.localRule(nil, "RULE-SET,North / AI,North / US-02", choices))
    try await edit(.rule(nil, "MATCH,US", append: false))
    store.reload()
    let work = try #require(store.items.last)
    store.select(work.id)
    let doc = try await current()
    let catalog = ConfigurationCatalog(doc, label: work.name)
    #expect(catalog.links.dependencies == [source.id])
    #expect(ConfigurationCatalog.referenceIssues(in: [catalog, source], personal: nil).isEmpty)
    #expect(ConfigurationCatalog.referenceIssues(in: [catalog], personal: nil)[catalog.id] != nil)
    #expect(catalog.preview(in: [source, catalog], personal: nil).groups.first?.members.first?.id == id)
    #expect(doc[.nodes].isEmpty && doc[.rules].count == 2 && !doc.mergeBlocked)
    #expect(doc.links.ruleTargets["North / US-02"] == id && doc.links.ruleSets.count == 1)
    await store.createLocal(name: "Copy", copying: doc)
    let copy = try await current()
    #expect(copy.id != doc.id && copy.links.defaults == links.defaults)
    #expect(copy.links.identities["proxy-groups:US"] != doc.links.identities["proxy-groups:US"])
    try await edit(.delete(.rules, [0, 1]))
    #expect(try await current()[.rules].isEmpty)
}

@Test func subscriptionMembershipAndLostSelection() throws {
    let source = try SourceYAML.document("""
    proxies: [{name: A, type: http, server: example.invalid, port: 80}]
    proxy-groups: [{name: Test, type: select, proxies: [A, DIRECT]}]
    """, id: UUID(), version: UUID())
    var edits = SourceOverrides()
    var links = ConfigurationLinks()
    var options = MemberSettings(type: "select")
    options.removed = ["A"]
    links.groups["Test"] = options
    try edits.apply(.links(links), to: source)
    let catalog = ConfigurationCatalog(try edits.merge(source), label: "Test")
    let group = try #require(catalog.preview(in: [catalog], personal: nil).groups.first)
    #expect(group.members == [.direct])
    var state = SessionState()
    state.mockSelections[catalog.key] = [group.id: "gone"]
    #expect(ProxySelection(profile: catalog.key, groups: [group], state: state).selected(group) == nil)
    try edits.apply(.fragment(.nodes, nil, "{name: Extra, type: http, server: example.invalid, port: 80}"), to: source)
    let combined = ConfigurationCatalog(try edits.merge(source), label: "Test")
    #expect(combined.preview(in: [combined], personal: nil).groups.first?.members == [.direct])
    try edits.apply(.enable(false), to: source)
    let original = ConfigurationCatalog(try edits.merge(source), label: "Test")
    #expect(original.preview(in: [original], personal: nil).groups.first?.members.count == 2)
}

@Test @MainActor func encryptedBackupRestoresPersonalWithConfiguration() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = TestSecrets()
    let personal = PersonalFiles(directory: root.appending(path: "Data"))
    let library = try PersonalEditor.applying(.resource(.fragment(.nodes, nil,
        "{name: Office, type: socks5, server: example.invalid, port: 1080}")), to: PersonalLibrary())
    var legacy = PersonalRule()
    legacy.name = "Editor"
    legacy.processes = ["/Apps/Editor.app/Contents/MacOS/Editor"]
    legacy.exit = .personal(library.servers[0].id)
    var bundle = legacy.copy()
    bundle.processes = []
    bundle.bundlePaths = ["/Apps/Editor.app"]
    bundle.bundleIdentifiers = ["/Apps/Editor.app": "test.editor"]
    var patterns = bundle.copy()
    patterns.processPatterns = ["language_server_*", "/opt/node/*/bin/node"]
    let rules = [patterns, legacy, bundle]
    _ = try personal.save(library.replacingRules(rules), expected: nil)
    let files = MaintenanceFiles(root: root, secrets: keys)
    let snapshot = try files.snapshot(AppSettings(), state: nil, login: nil, includeSources: true)
    #expect(snapshot.containsPersonal)
    #expect(try !files.snapshot(AppSettings(), state: nil, login: nil, includeSources: false).containsPersonal)
    let data = try snapshot.encrypted(password: "test-only-passphrase")
    #expect(data.range(of: Data("Office".utf8)) == nil)
    let target = root.appending(path: "Restore")
    let restored = MaintenanceFiles(root: target, secrets: TestSecrets())
    let settings = SettingsStore(repository: SettingsFiles(directory: target))
    _ = try restored.restore(SettingsArchive.decrypt(data, password: "test-only-passphrase"), store: settings)
    let recovered = try PersonalFiles(directory: target.appending(path: "Data")).load().0
    #expect(recovered.servers.first?.id == library.servers.first?.id)
    #expect(recovered.rules == rules)
    #expect(data.range(of: Data("/Apps/Editor.app".utf8)) == nil)
}

@Test func personalGroupWithoutActiveConfiguration() {
    var state = SessionState()
    let group = ProxyGroup(id: "personal:test", name: "Office", members: [.direct, .reject], currentID: nil)
    let selection = ProxySelection(profile: "", groups: [group], state: state)
    selection.choose(ProxyMember.reject.id, in: group.id, state: &state)
    selection.saveFavorites([group.id], state: &state)
    state.mockProfile = UUID().uuidString
    selection.choose(ProxyMember.direct.id, in: group.id, state: &state)
    selection.saveFavorites([], state: &state)
    let updated = ProxySelection(profile: state.mockProfile, groups: [group], state: state)
    #expect(updated.selected(group) == .reject)
    #expect(updated.favorites.map(\.id) == [group.id])
}

@Test func removedMemberDoesNotReenterFromDynamicNodes() throws {
    let source = try SourceYAML.document("""
    proxies: [{name: US, type: http, server: example.invalid, port: 80}]
    proxy-groups:
      - {name: Dynamic, type: select, proxies: [US, DIRECT], include-all-proxies: true}
      - {name: Fixed, type: select, proxies: [US]}
    """, id: UUID(), version: UUID())
    var options = MemberSettings(type: "select")
    options.removed = ["US"]
    var links = ConfigurationLinks()
    links.groups["Dynamic"] = options
    links.groups["Fixed"] = options
    var edits = SourceOverrides()
    try edits.apply(.links(links), to: source)
    #expect(try edits.merge(source).mergeBlocked)
    links.groups["Fixed"] = nil
    try edits.apply(.links(links), to: source)
    let catalog = ConfigurationCatalog(try edits.merge(source), label: "North")
    #expect(!catalog.blocked)
    #expect(catalog.preview(in: [catalog], personal: nil).groups.first?.members == [.direct])
    var scope = NodeScope()
    scope.nodes = [catalog.id, UUID()]
    scope.providers[catalog.id] = ["missing"]
    #expect(scope.available(in: [catalog]).owners == [catalog.id])
    #expect(scope.available(in: [catalog]).providers.isEmpty)
}

@Test @MainActor func localReferencesProtectAllReplacementPaths() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in throw Subscription.Failure.network }
    let store = SubscriptionStore(repository: files)
    await store.createLocal(name: "North")
    let item = try #require(store.selected)
    func edit(_ change: SourceChange) async throws {
        let doc = try await store.document(for: #require(store.selected))
        try #require(store.beginEditing(doc))
        defer { store.endEditing(item.id) }
        try await store.save(change, document: doc)
    }
    try await edit(.fragment(.nodes, nil, "{name: US, type: http, server: example.invalid, port: 80}"))
    let original = try #require(store.selected)
    let doc = try await store.document(for: original)
    let token = try #require(ConfigurationCatalog(doc, label: "North").nodes.first?.id)
    store.resourceBlocker = { $0 == token ? "referenced" : nil }
    let replacement = "proxies: [{name: JP, type: http, server: example.invalid, port: 80}]"
    await #expect(throws: SourceIssue.invalid("referenced")) { try await edit(.raw(replacement)) }
    let url = root.appending(path: "new.yaml")
    try Data(replacement.utf8).write(to: url)
    await store.importFiles([url], replacing: item.id)
    #expect(store.errorMessage == "referenced")
    store.resourceBlocker = nil
    store.nodeBlocker = { id, names in id == item.id && names.contains("US") ? "personal" : nil }
    await #expect(throws: SourceIssue.invalid("personal")) { try await edit(.fields(.nodes, 0, ["name":"JP"])) }
    #expect(store.selected?.cacheID == original.cacheID)
}

@Test @MainActor func catalogReadsAndCacheEvictionPreserveOverrides() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let yaml = """
    proxy-groups: [{name: Primary, type: select, proxies: [DIRECT]}]
    rules: ['DOMAIN,site.example,REJECT', 'MATCH,Primary']
    """
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        SubscriptionPayload(data: Data(yaml.utf8))
    }
    let store = SubscriptionStore(repository: repo)
    try #require(store.addSource(URL(string: "https://example.org")!))
    try await settle(store)
    let item = try #require(store.selected)
    let original = try await store.document(for: item)
    let catalog = try await store.document(for: item, cacheForEditing: false)
    let expected = ConfigurationCatalog(original, label: "Test")
    #expect(expected.primary != nil)
    #expect(ConfigurationCatalog(catalog, label: "Test").primary == expected.primary)
    #expect(original[.rules].map(\.ruleIssue) == catalog[.rules].map(\.ruleIssue))
    try #require(store.beginEditing(original))
    store.discardEditingCache()
    #expect(store.editing == item.id)
    try await store.save(.rule(nil, "DOMAIN,extra.example,DIRECT", append: true), document: original)
    store.endEditing(item.id)
    store.discardEditingCache()
    let updated = try await store.document(for: item, cacheForEditing: false)
    #expect(updated[.rules].map(\.origin) == [.original, .append, .fallback])
    #expect(updated.revision == store.revisions[item.id])
    #expect(ConfigurationCatalog(updated, label: "Test").primary == expected.primary)
    #expect(!store.beginEditing(original))
    let detail = try await store.document(for: item)
    #expect(updated.mergedText == detail.mergedText)
    #expect(updated.mergeBlocked == detail.mergeBlocked)
    #expect(updated.parsedRules.map(\.raw) == updated[.rules].map(\.yaml))
    #expect(try ConfigurationRules(updated).rows.map(\.target) == ConfigurationRules(detail).rows.map(\.target))
}

@Test @MainActor func plainCatalogTracksSourceAndOverrideChanges() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let yaml = """
    proxies: [{name: SampleEndpoint, type: http, server: example.invalid, port: 80}]
    proxy-groups: [{name: Primary, type: select, proxies: [SampleEndpoint, DIRECT]}]
    rules: ['MATCH,Primary']
    """
    let repo = SubscriptionFiles(data: root, subscriptions: root, secrets: TestSecrets()) { _ in
        SubscriptionPayload(data: Data(yaml.utf8))
    }
    let store = SubscriptionStore(repository: repo)
    try #require(store.addSource(URL(string: "https://example.org")!))
    try await settle(store)
    let item = try #require(store.selected)
    let version = try #require(item.cacheID)
    let folder = root.appending(path: item.id.uuidString)
    let file = folder.appending(path: "catalog.json")
    let first = try await store.catalog(for: item)
    try #require(!first.blocked && first.primary != nil && first.nodes.count == 1)
    let stored = try Data(contentsOf: file)
    #expect(stored.range(of: Data("SampleEndpoint".utf8)) != nil)
    let hit = try await store.catalog(for: item)
    #expect(try Data(contentsOf: file) == stored)
    #expect(hit.nodes == first.nodes)
    #expect(hit.summary == first.summary)
    #expect(hit.summary.nodes == 1 && hit.summary.groups == 1 && hit.summary.rules == 1)
    let full = try await store.document(for: item)
    #expect(hit.personalEndpoints.map(\.values) == full.personalEndpoints.map(\.values))
    #expect(hit.savedLinks == first.savedLinks)
    #expect(hit.preview(in: [hit], personal: nil).groups.first?.members == first.preview(in: [first], personal: nil).groups.first?.members)
    try Data("broken".utf8).write(to: file)
    let rebuilt = try await store.catalog(for: item)
    #expect(rebuilt.primary == first.primary)
    #expect(try Data(contentsOf: file).count > 6)
    let renamed = try await repo.catalog(item, label: "New", revision: 7)
    #expect(renamed.nodes.first?.source == "New" && renamed.revision == 7)
    let doc = try await store.document(for: item)
    try #require(store.beginEditing(doc))
    try await store.save(.delete(.rules, [0]), document: doc)
    store.endEditing(item.id)
    try stored.write(to: file)
    let changed = try await store.catalog(for: item)
    #expect(changed.primary == nil)
    #expect(changed.summary.rules == 0)
    #expect(changed.revision == store.revisions[item.id])
    let merged = try await repo.document(item, cacheForEditing: false)
    #expect(!merged.damagedOverrides)
    try Data("broken".utf8).write(to: folder.appending(path: "overrides.json"))
    let blocked = try await store.catalog(for: item)
    #expect(blocked.blocked)
    let damaged = try await repo.document(item, cacheForEditing: false)
    #expect(damaged.damagedOverrides)
    try Data("broken".utf8).write(to: folder.appending(path: "\(version).yaml"))
    await #expect(throws: (any Error).self) { try await repo.document(item, cacheForEditing: false) }
    await #expect(throws: (any Error).self) { try await repo.catalog(item, label: first.label, revision: 0) }
}

@Test @MainActor func editingAddressRetainsLastGoodCacheAndChangesNextFetch() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try #require(subscriptionURL("https://example.org/first"))
    let second = try #require(subscriptionURL("https://new.example.org/second"))
    let files = SubscriptionFiles(data: root, subscriptions: root, secrets: SourceFiles(directory: root)) { url in
        guard url == first else { throw Subscription.Failure.network }
        return SubscriptionPayload(data: Data("proxies: [{name: Example, type: http, server: example.org, port: 80}]".utf8))
    }
    let store = SubscriptionStore(repository: files)
    #expect(store.addSource(first))
    try await settle(store)
    let item = try #require(store.selected)
    let version = try #require(item.cacheID)
    #expect(store.updateSubscription(item, url: first, previous: first, name: "Example A", automatic: false, hours: 6))
    #expect(store.busy.isEmpty)
    let renamed = try #require(store.selected)
    #expect(renamed.name == "Example A" && !renamed.automatic && renamed.hours == 6)
    #expect(!store.updateSubscription(item, url: second, previous: first, name: "Stale", automatic: true, hours: 3))
    #expect(store.updateSubscription(renamed, url: second, previous: first, name: "Example B", automatic: true, hours: 24))
    try await settle(store)
    let reopened = SubscriptionStore(repository: files)
    let saved = try #require(reopened.selected)
    #expect(try reopened.address(for: saved) == second)
    #expect(saved.name == "Example B" && saved.automatic && saved.hours == 24)
    #expect(saved.host == second.host && saved.failed && saved.cacheID == version)
    #expect(!reopened.changeAddress(first.absoluteString, previous: first, id: item.id))
}

@Test func overrideRemovalTracksExactSourceBytesAcrossRefresh() throws {
    let id = UUID()
    func raw(_ name: String) throws -> SourceDocument {
        try SourceYAML.document("""
        proxies: [{name: 'N\(name)', type: direct}]
        proxy-groups: [{name: 'G\(name)', type: select, proxies: [DIRECT]}]
        proxy-providers: {'P\(name)': {type: inline, payload: [{name: A, type: direct}]}}
        rule-providers: {'R\(name)': {type: inline, behavior: domain, payload: [example.org]}}
        rules: ['DOMAIN,example.org,T\(name)']
        """, id: id, version: UUID())
    }
    let left = try raw("\u{e9}"), right = try raw("e\u{301}")
    for kind in ResourceKind.allCases {
        var edits = SourceOverrides()
        func reopen() throws {
            edits = try JSONDecoder().decode(SourceOverrides.self, from: JSONEncoder().encode(edits))
        }
        try edits.apply(.delete(kind, [0]), to: left)
        try reopen()
        #expect(try edits.merge(left)[kind].isEmpty)
        let updated = try edits.merge(right)
        #expect(updated.removed[kind]?.first?.yaml.isEmpty == true)
        try #require(updated[kind].count == 1)
        #expect(updated[kind][0].key(kind).utf8.elementsEqual(right[kind][0].key(kind).utf8))
        try edits.apply(.delete(kind, [0]), to: updated)
        try reopen()
        let both = try edits.merge(right)
        #expect(both[kind].isEmpty)
        #expect(both.removed[kind]?.count == 2)
        #expect(both.removed[kind]?.last?.yaml.isEmpty == false)
        try edits.apply(.restore(kind, [0]), to: both)
        try reopen()
        #expect(try edits.merge(left)[kind].count == 1)
        #expect(try edits.merge(right)[kind].isEmpty)
    }
}

@Test func legacyRemovalReservesOnlyTheOriginalSpelling() throws {
    let old = "\u{e9}", other = "e\u{301}"
    let json = """
    {"version":1,"enabled":true,"sections":{"proxy-providers":{"remove":["\(old)"],"add":[],"masked":["\(old)"]}},"append":[]}
    """
    var edits = try JSONDecoder().decode(SourceOverrides.self, from: Data(json.utf8))
    let body = "{type: inline, payload: [{name: A, type: direct}]}"
    let raw = try SourceYAML.document("proxy-providers: {'\(old)': \(body)}", id: UUID(), version: UUID())
    let hidden = try edits.merge(raw)
    #expect(hidden.removed[.proxyProviders]?.first?.title == "••••")
    #expect(throws: SourceIssue.self) {
        try edits.apply(.fragment(.proxyProviders, nil, "'\(old)': \(body)"), to: hidden)
    }
    try edits.apply(.fragment(.proxyProviders, nil, "'\(other)': \(body)"), to: hidden)
    let active = try edits.merge(raw)
    #expect(active.conflicts.isEmpty)
    #expect(active[.proxyProviders].first?.key(.proxyProviders).utf8.elementsEqual(other.utf8) == true)
    let collision = try SourceYAML.document("proxy-providers: {'\(other)': \(body)}", id: raw.id, version: UUID())
    #expect(try edits.merge(collision).conflicts[.proxyProviders]?.count == 1)
}
