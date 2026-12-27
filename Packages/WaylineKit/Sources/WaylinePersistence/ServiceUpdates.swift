import CryptoKit
import Foundation
import WaylineDomain

/// Trust only the app's keys. The manifest supplies an immutable filename, never a host.
public struct ServiceUpdates: Sendable {
    public enum Failure: Error { case noKey, signature, format, integrity, transfer, obsolete }
    struct Envelope: Codable {
        let payload, signature: Data
    }
    struct Manifest: Codable {
        let version: Int
        let revision: UUID
        let published: Int
        let file: String
        let length: Int
        let sha256: String
    }
    struct Package: Codable {
        let envelope: Data
        let body: Data
    }
    public struct Candidate: Sendable {
        public let services: RoutingServices
        let base: UUID?
        let official: UUID?
        let restored: [String: UUID]
        let receipt: Data
    }
    private let files: PersonalFiles
    private let keys: [Data]
    private let download: @Sendable (String, Int) async throws -> Data

    public init(files: PersonalFiles) {
        let url = PersonalFiles.resource("Routing-Keys", extension: "txt")
        let contents = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        self.init(files: files, keys: contents.split(whereSeparator: \.isNewline).compactMap { Data(base64Encoded: String($0)) },
                  download: Self.fetch)
    }

    init(files: PersonalFiles, keys: [Data], download: @escaping @Sendable (String, Int) async throws -> Data) {
        self.files = files
        self.keys = keys
        self.download = download
    }

    private static func fetch(_ name: String, limit: Int) async throws -> Data {
        let base = URL(string: "https://raw.githubusercontent.com/Songzhizong/wayline/service-data/")!
        var request = URLRequest(url: base.appendingPathComponent(name), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 35)
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= limit else {
            throw Failure.transfer
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw Failure.integrity }
            data.append(byte)
        }
        return data
    }

    private func manifest(_ data: Data) throws -> Manifest {
        guard data.count <= 16384, let signed = try? JSONDecoder().decode(Envelope.self, from: data),
              keys.contains(where: { key in
                  let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: key)
                  return verifier?.isValidSignature(signed.signature, for: signed.payload) == true
              }) else { throw Failure.signature }
        guard let value = try? JSONDecoder().decode(Manifest.self, from: signed.payload),
              value.version == 1, value.file == value.revision.uuidString.lowercased() + ".json",
              (1...4194304).contains(value.length), value.published > 0 else { throw Failure.format }
        return value
    }

    private func verify(_ package: Package) throws -> RoutingServices {
        let index = try manifest(package.envelope)
        guard package.body.count == index.length,
              SHA256.hash(data: package.body).map({ String(format: "%02x", $0) }).joined() == index.sha256
        else { throw Failure.integrity }
        guard let result = try? JSONDecoder().decode(RoutingServices.self, from: package.body),
              result.revision == index.revision, result.official == index.revision,
              result.published == index.published, !result.catalog.isEmpty,
              result.catalog.count == result.entries.count, result.restored.isEmpty, result.retired.isEmpty
        else { throw Failure.format }
        return result
    }

    private var folder: URL { files.serviceFile.deletingLastPathComponent() }
    private var official: URL { folder.appending(path: "official.json") }
    private var checked: URL { folder.appending(path: "checked") }
    public var lastCheck: Date? {
        guard let data = try? Data(contentsOf: checked) else { return nil }
        return try? JSONDecoder().decode(Date.self, from: data)
    }

    public var configured: Bool { !keys.isEmpty }

    public func check() async throws -> Bool {
        guard !keys.isEmpty else { throw Failure.noKey }
        let base = files.readServices()
        let envelope = try await download("manifest.json", 16384)
        let index = try manifest(envelope)
        let body: Data
        if let bytes = try? Data(contentsOf: official),
           let cached = try? JSONDecoder().decode(Package.self, from: bytes),
           (try? manifest(cached.envelope).sha256) == index.sha256, (try? verify(cached)) != nil {
            body = cached.body
        } else {
            body = try await download(index.file, index.length)
        }
        let package = Package(envelope: envelope, body: body)
        let release = try verify(package)
        let receipt = try JSONEncoder().encode(package)
        try Task.checkCancellation()
        return try files.withWriter {
            let current = files.readServices()
            guard current.revision == base.revision, current.official == base.official,
                  current.restored == base.restored else { throw SourceIssue.stale }
            guard index.published >= (current.published ?? 0) else { throw Failure.obsolete }
            if let pending = try? pending(), let date = pending.services.published, date > index.published {
                throw Failure.obsolete
            }
            let changed = current.official != release.revision || current.restored.keys.contains(where: release.contains)
            if changed {
                try PrivateFiles.write(receipt, to: files.pendingServiceFile)
            } else {
                try PrivateFiles.write(receipt, to: official)
                // A successful check supersedes a damaged or obsolete staged copy.
                try? FileManager.default.removeItem(at: files.pendingServiceFile)
            }
            try PrivateFiles.write(JSONEncoder().encode(Date()), to: checked)
            return changed
        }
    }

    // Atomic reads are speculative. Activation rechecks both the receipt and the
    // local revisions under the writer lock, alongside the personal document.
    public func pending() throws -> Candidate? {
        let data: Data
        do { data = try Data(contentsOf: files.pendingServiceFile) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        guard let package = try? JSONDecoder().decode(Package.self, from: data) else { throw Failure.format }
        let release = try verify(package)
        let local = files.readServices()
        guard (release.published ?? 0) >= (local.published ?? 0) else { throw Failure.obsolete }
        guard local.official != release.revision || local.restored.keys.contains(where: release.contains) else { return nil }
        return Candidate(services: local.adopting(release), base: local.revision,
                         official: local.official, restored: local.restored, receipt: data)
    }

    /// Called after the actual candidate has passed configuration composition and core preflight.
    public func activate(_ candidate: Candidate, expected: Data?) throws {
        try files.withWriter {
            let current = files.readServices()
            guard current.revision == candidate.base, current.official == candidate.official,
                  current.restored == candidate.restored,
                  try files.snapshotLocked().digest == expected,
                  try Data(contentsOf: files.pendingServiceFile) == candidate.receipt
            else { throw SourceIssue.stale }
            let next = try JSONEncoder().encode(candidate.services)
            try PrivateFiles.write(candidate.receipt, to: official)
            if !current.entries.isEmpty {
                try PrivateFiles.write(JSONEncoder().encode(current), to: files.previousServiceFile)
            }
            try PrivateFiles.write(next, to: files.serviceFile)
            try? FileManager.default.removeItem(at: files.pendingServiceFile)
        }
    }
}

extension PersonalFiles {
    var pendingServiceFile: URL { serviceFile.deletingLastPathComponent().appending(path: "pending.json") }
}
