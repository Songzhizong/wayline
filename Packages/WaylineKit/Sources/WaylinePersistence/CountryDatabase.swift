import CryptoKit
import Darwin
import Foundation

/// Cache only public release assets. No subscription, credentials or user URLs are accepted.
public actor CountryDatabase {
    public enum Failure: Error { case download, integrity, storage, busy }
    public enum Result: Sendable { case current, updated, skipped }
    public struct Status: Sendable {
        public enum Source: Sendable { case bundled, cached, previous }
        public let source: Source
        public let release: Date?
        public let checked: Date?
    }
    private struct Seed: Decodable {
        let release: Date
        let sha256: String
    }
    typealias Fetch = @Sendable (URL, Int) async throws -> Data
    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int
            let digest: String?
            let updated_at: Date?
        }
        let assets: [Asset]
    }
    private struct Manifest: Codable {
        var versions: [String]
        var checked: Date
        var releases: [String: Date]?
    }
    private static let limit = 32 << 20
    private let directory: URL
    private let resources: URL?
    private let fetch: Fetch
    private let validate: @Sendable (Data) async throws -> Void
    private var busy = false
    private var retryAfter = Date.distantPast

    public init(root: URL, resources: URL? = nil, validate: @escaping @Sendable (Data) async throws -> Void) {
        self.init(root: root, resources: resources, fetch: Self.download, validate: validate)
    }

    init(root: URL, resources: URL? = nil, fetch: @escaping Fetch, validate: @escaping @Sendable (Data) async throws -> Void) {
        directory = root.appending(path: "Resources/GeoIP")
        self.resources = resources
        self.fetch = fetch
        self.validate = validate
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated func read(_ file: URL, limit: Int) -> Data? {
        guard file.resolvingSymlinksInPath().path == file.standardizedFileURL.path else { return nil }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= limit, let data = try? handle.read(upToCount: limit + 1),
              data.count == info.st_size else { return nil }
        return data
    }

    private nonisolated var manifest: Manifest? {
        guard let bytes = read(directory.appending(path: "manifest.json"), limit: 4096),
              let value = try? JSONDecoder().decode(Manifest.self, from: bytes),
              value.versions.count <= 2, value.versions.allSatisfy({
                  $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }) else { return nil }
        return value
    }

    private nonisolated func version(_ id: String) -> Data? {
        guard let bytes = read(directory.appending(path: id + ".metadb"), limit: Self.limit),
              Self.hash(bytes) == id else { return nil }
        return bytes
    }

    private nonisolated var seed: Seed? {
        guard let resources, let bytes = read(resources.appending(path: "Country.json"), limit: 4096) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Seed.self, from: bytes)
    }

    // The settings page and the compiler must agree even if the latest file was damaged.
    private nonisolated func selected() -> (data: Data, status: Status)? {
        let record = manifest
        let seed = seed
        var older: (Data, Status)?
        if let record {
            for (index, id) in record.versions.enumerated() {
                guard let data = version(id) else { continue }
                let date = record.releases?[id]
                let status = Status(source: index == 0 ? .cached : .previous, release: date, checked: record.checked)
                if let seed, (date ?? record.checked) < seed.release {
                    older = (data, status)
                    break
                }
                return (data, status)
            }
        }
        guard let resources, let seed,
              let data = read(resources.appending(path: "Country.mmdb"), limit: Self.limit),
              Self.hash(data) == seed.sha256 else { return older }
        return (data, Status(source: .bundled, release: seed.release, checked: record?.checked))
    }

    public nonisolated func snapshot() -> Data? { selected()?.data }
    public func status() -> Status? { selected()?.status }

    public func isDue(after hours: Int) -> Bool {
        guard !busy, Date() >= retryAfter else { return false }
        guard let last = manifest?.checked ?? seed?.release else { return true }
        let elapsed = Date().timeIntervalSince(last)
        return elapsed < 0 || elapsed >= Double(max(1, hours)) * 3600
    }

    public func update(ifDueAfter hours: Int? = nil) async throws -> Result {
        if let hours, !isDue(after: hours) { return .skipped }
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        retryAfter = Date().addingTimeInterval(3600)
        let api = URL(string: "https://api.github.com/repos/MetaCubeX/meta-rules-dat/releases/tags/latest")!
        let metadata = try await fetch(api, 2 << 20)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let asset = try decoder.decode(Release.self, from: metadata).assets.first(where: { $0.name == "geoip.metadb" }),
              (1...Self.limit).contains(asset.size), let digest = asset.digest, digest.hasPrefix("sha256:") else {
            throw Failure.integrity
        }
        let id = String(digest.dropFirst(7))
        guard id.utf8.count == 64, id.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { throw Failure.integrity }
        let cached = manifest?.versions.first == id ? version(id) : nil
        let data: Data
        if let cached { data = cached }
        else {
            let url = URL(string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb")!
            data = try await fetch(url, asset.size)
        }
        guard data.count == asset.size, Self.hash(data) == id else { throw Failure.integrity }
        try await validate(data)
        try Task.checkCancellation()
        try publish(data, id: id, release: asset.updated_at)
        return cached == nil ? .updated : .current
    }

    private func publish(_ bytes: Data, id: String, release: Date?) throws {
        let fm = FileManager.default
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else { throw Failure.storage }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.storage }
        try PrivateFiles.withDirectoryLock(fd, busy: Failure.busy) {
            try publishLocked(bytes, id: id, release: release, directoryFD: fd)
        }
    }

    private func publishLocked(_ bytes: Data, id: String, release: Date?, directoryFD fd: Int32) throws {
        let prior = manifest
        let old = prior?.versions ?? []
        if let release, let current = old.first, let latest = prior?.releases?[current],
           release < latest, version(current) != nil { throw Failure.integrity }
        let retained = old.first { $0 != id && version($0) != nil }
        let versions = [id] + (retained.map { [$0] } ?? [])
        if version(id) == nil {
            try bytes.write(to: directory.appending(path: id + ".metadb"), options: .atomic)
        }
        var dates = prior?.releases?.filter { versions.contains($0.key) } ?? [:]
        if let release { dates[id] = release }
        let record = Manifest(versions: versions, checked: Date(), releases: dates)
        try JSONEncoder().encode(record).write(to: directory.appending(path: "manifest.json"), options: .atomic)
        // Live and rollback candidates hold their own verified bytes.
        for stale in old where !versions.contains(stale) {
            // Never recurse into a directory substituted for an obsolete file.
            _ = unlinkat(fd, stale + ".metadb", 0)
        }
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard response.url?.host == "github.com", let url = request.url,
                  url.scheme == "https", url.host == "release-assets.githubusercontent.com",
                  url.port == nil, url.user == nil, url.password == nil else { return completionHandler(nil) }
            completionHandler(request)
        }
    }

    private static func download(_ url: URL, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= limit else {
            throw Failure.download
        }
        var bytes = Data()
        bytes.reserveCapacity(limit)
        for try await byte in stream {
            guard bytes.count < limit else { throw Failure.download }
            bytes.append(byte)
        }
        return bytes
    }
}
