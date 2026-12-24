import CryptoKit
import Foundation
import Testing
import WaylineDomain
import WaylineRuntimeAPI
@testable import WaylinePersistence
@testable import WaylineBridgeMihomo

@Test func countrySnapshotBindsOnlyReachableRules() throws {
    let doc = try compilationDocument("""
    dns: {enable: true, nameserver-policy: {example.invalid: 192.0.2.1}}
    hosts: {example.invalid: 192.0.2.2}
    rules: ['GEOIP,CN,REJECT,no-resolve', 'MATCH,DIRECT']
    """)
    #expect(doc.notices.contains { $0.contains("分域") })
    #expect(doc.notices.contains { $0.contains("Hosts") })
    #expect(!doc.notices.joined().contains("example.invalid"))
    let input = try compilationInput(doc)
    #expect(throws: CompilationDiagnostic.self) { try MihomoCompiler.compile(input) }
    let a = try MihomoCompiler.compile(input) { Data([1]) }
    let b = try MihomoCompiler.compile(input) { Data([2]) }
    #expect(a.yaml == b.yaml)
    #expect(a.revision.contentDigest != b.revision.contentDigest)
    let yaml = String(decoding: a.yaml, as: UTF8.self)
    #expect(yaml.contains("GEOIP,CN,REJECT,no-resolve"))
    #expect(!yaml.contains("example.invalid"))
    let direct = try MihomoCompiler.compile(compilationInput(doc, mode: .direct)) {
        Issue.record("Direct mode accessed GeoIP")
        return nil
    }
    #expect(direct.country == nil)
    for row in ["GEOIP,US,DIRECT", "SRC-GEOIP,CN,DIRECT", "GEOIP,CN,DIRECT,src", "AND,((GEOIP,CN),(NETWORK,TCP)),DIRECT"] {
        let other = try compilationInput(compilationDocument("rules: ['\(row)', 'MATCH,REJECT']"))
        let compiled = try MihomoCompiler.compile(other) { Data([1]) }
        #expect(compiled.country != nil)
        #expect(String(decoding: compiled.yaml, as: UTF8.self).contains(row))
    }
}

@Test func countryCacheRejectsInvalidReplacements() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: root) }
    func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func db(_ data: Data, wrong: Bool = false) -> CountryDatabase {
        let id = hash(wrong ? Data([0]) : data)
        let release = Data("""
        {"assets":[{"name":"geoip.metadb","size":\(data.count),"digest":"sha256:\(id)"}]}
        """.utf8)
        return CountryDatabase(root: root, fetch: { url, _ in url.host == "api.github.com" ? release : data },
                               validate: { if $0 == Data([3]) { throw CountryDatabase.Failure.integrity } })
    }
    let first = Data([1]), second = Data([2])
    let a = db(first)
    _ = try await a.update(ifDueAfter: 24)
    #expect(a.snapshot() == first)
    #expect(await a.isDue(after: 24) == false)
    // A real second writer must still fail immediately and leave the cache intact.
    do {
        let fd = open(root.appending(path: "Resources/GeoIP").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        defer { flock(fd, LOCK_UN) }
        do {
            _ = try await db(second).update()
            Issue.record("Overwrote a locked country cache")
        } catch CountryDatabase.Failure.busy {}
        #expect(a.snapshot() == first)
    }
    _ = try await a.update()
    #expect(a.snapshot() == first)
    let pinned = try MihomoBridge.Candidate(
        compilationInput(compilationDocument("rules: ['GEOIP,CN,REJECT','MATCH,DIRECT']")),
        profile: "fixture", labels: [:], loadCountry: a.snapshot)
    _ = try await a.update()
    await #expect(throws: CountryDatabase.Failure.self) { try await db(second, wrong: true).update() }
    await #expect(throws: CountryDatabase.Failure.self) { try await db(Data([3])).update() }
    #expect(a.snapshot() == first)
    _ = try await db(second).update()
    #expect(a.snapshot() == second)
    #expect(pinned.output.country?.data == first)
    let file = root.appending(path: "Resources/GeoIP/\(hash(second)).metadb")
    try Data([4]).write(to: file)
    #expect(a.snapshot() == first)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root)
    #expect(a.snapshot() == first)
}

@Test func countrySeedAndScheduledUpdates() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
    defer { try? fm.removeItem(at: root) }
    let resources = root.appending(path: "Bundle")
    try fm.createDirectory(at: resources, withIntermediateDirectories: true)
    func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    let seed = Data("offline".utf8)
    let package = resources.appending(path: "Country.mmdb")
    try seed.write(to: package)
    try Data("""
    {"release":"2020-01-01T00:00:00Z","sha256":"\(digest(seed))"}
    """.utf8).write(to: resources.appending(path: "Country.json"))
    func database(_ bytes: Data, date: String = "2022-01-01T00:00:00Z") -> CountryDatabase {
        let release = Data("""
        {"assets":[{"name":"geoip.metadb","size":\(bytes.count),"updated_at":"\(date)","digest":"sha256:\(digest(bytes))"}]}
        """.utf8)
        return CountryDatabase(root: root, resources: resources, fetch: { url, _ in
            if bytes.isEmpty { throw CountryDatabase.Failure.download }
            return url.host == "api.github.com" ? release : bytes
        }, validate: { if $0 == Data([0]) { throw CountryDatabase.Failure.integrity } })
    }
    let offline = database(Data())
    #expect(offline.snapshot() == seed)
    #expect(await offline.status()?.source == .bundled)
    #expect(await offline.isDue(after: 168))
    await #expect(throws: CountryDatabase.Failure.self) { try await offline.update(ifDueAfter: 168) }
    #expect(await offline.isDue(after: 168) == false)
    #expect(offline.snapshot() == seed)
    let input = try compilationInput(compilationDocument("rules: ['GEOIP,CN,DIRECT','MATCH,REJECT']"))
    let candidate = try MihomoCompiler.compile(input, loadCountry: offline.snapshot)
    #expect(candidate.country?.data == seed)
    let old = database(Data([9]), date: "2019-12-01T00:00:00Z")
    _ = try await old.update()
    #expect(old.snapshot() == seed)
    let first = Data([1]), second = Data([2])
    let online = database(first)
    _ = try await online.update()
    #expect(await online.status()?.source == .cached)
    #expect(await online.status()?.release == Date(timeIntervalSince1970: 1640995200))
    #expect(online.snapshot() == first)
    await #expect(throws: CountryDatabase.Failure.self) { try await old.update() }
    await #expect(throws: CountryDatabase.Failure.self) { try await database(Data([0])).update() }
    #expect(online.snapshot() == first)
    _ = try await database(second, date: "2023-01-01T00:00:00Z").update()
    #expect(online.snapshot() == second)
    #expect(candidate.country?.data == seed)
    let cache = root.appending(path: "Resources/GeoIP")
    try Data([7]).write(to: cache.appending(path: digest(second) + ".metadb"))
    #expect(online.snapshot() == first)
    #expect(await online.status()?.source == .previous)
    try fm.removeItem(at: cache.appending(path: digest(first) + ".metadb"))
    #expect(online.snapshot() == seed)
    try Data("broken".utf8).write(to: cache.appending(path: "manifest.json"))
    #expect(online.snapshot() == seed)
    try Data([0]).write(to: package)
    #expect(online.snapshot() == nil)
    #expect(await online.status() == nil)
}

@Test func geoUpdateSettingsKeepExplicitOptOut() throws {
    var settings = KernelSettings()
    #expect(settings.geo.autoUpdate && settings.geo.intervalHours == 168)
    settings.geo.autoUpdate = false
    settings.geo.intervalHours = 13
    let saved = try JSONEncoder().encode(settings)
    #expect(try JSONDecoder().decode(KernelSettings.self, from: saved).geo == settings.geo)
}
