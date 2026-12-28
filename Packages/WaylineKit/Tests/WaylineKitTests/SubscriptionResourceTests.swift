import Foundation
import Testing
import WaylineApplication
import WaylineDomain
import WaylinePersistence

@Test @MainActor func subscriptionResourcesResolveOriginalOwnersAndSearchAcrossPages() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = SubscriptionFiles(data: root, subscriptions: root)
    let file = root.appending(path: "Example.yaml")
    let first = (1...100).map { "  - DOMAIN,n\($0).example.org,DIRECT" }.joined(separator: "\n")
    let text = """
    proxies:
      - {name: Shared, type: direct}
    proxy-groups:
      - {name: A, type: select, proxies: [Shared], use: [Shared]}
      - {name: B, type: select, proxies: [A]}
    proxy-providers:
      Shared: {type: inline, payload: [{name: Inside, type: direct}]}
    rule-providers:
      Shared: {type: inline, behavior: domain, payload: [login.example.org]}
    rules:
    \(first)
      - OR,((RULE-SET,Shared),(RULE-SET,Shared)),A
      - RULE-SET,Shared,B
      - RULE-SET,Shared,B
      - MATCH,B
    """
    try Data(text.utf8).write(to: file)
    let store = SubscriptionStore(repository: files)
    await store.importFiles([file])
    let item = try #require(store.selected)
    let doc = try await store.originalDocument(for: item)
    let index = try await SubscriptionResources(doc)
    typealias Key = SubscriptionResources.Key
    #expect(index.fallback == Key(.groups, 1))
    #expect(index.references(Key(.ruleProviders, 0)) == [100, 101, 102].map { Key(.rules, $0) })
    #expect(Set(index.targets(Key(.rules, 100))) == [Key(.groups, 0), Key(.ruleProviders, 0)])
    #expect(index.references(Key(.groups, 0)) == [Key(.groups, 1), Key(.rules, 100)])
    #expect(index.pool("Shared") == Key(.proxyProviders, 0))
    #expect(index.outbound("Shared") == Key(.nodes, 0))
    #expect(index.outbound("Inside") == nil)
    #expect(index.count(Key(.proxyProviders, 0)) == 1)
    var filter = SubscriptionResources.Filter()
    filter.query = "SHARED  B"
    #expect(try await index.rows(.rules, filter: filter) == [101, 102])
    filter.referringRules = [100, 102]
    #expect(try await index.rows(.rules, filter: filter) == [102])
    filter.referringRules = []
    #expect(try await index.rows(.rules, filter: filter).isEmpty)
    filter.referringRules = nil
    filter.query = "shared select"
    #expect(try await index.rows(.groups, filter: filter) == [0])
    filter.query = "shared"
    filter.types = ["OR", "RULE-SET"]
    #expect(try await index.rows(.rules, filter: filter) == [100, 101, 102])
    filter.types = ["MATCH"]
    #expect(try await index.rows(.rules, filter: filter).isEmpty)
    let catalog = try await store.catalog(for: item)
    var library = PersonalLibrary()
    library.links = [.init(source: item.id, original: "Shared", name: "Example")]
    let personal = await SubscriptionImpactContext(library: library, sources: [catalog]).current()
    let token = ConfigurationCatalog.identity(doc, doc[.nodes][0], .nodes)
    #expect(personal.consumers(of: token).map(\.kind) == [.link])
    #expect(index.references(Key(.nodes, 0)) == [Key(.groups, 0)])
    let merged = try await store.document(for: item)
    await #expect(throws: SourceIssue.stale) { try await SubscriptionResources(merged) }
}
