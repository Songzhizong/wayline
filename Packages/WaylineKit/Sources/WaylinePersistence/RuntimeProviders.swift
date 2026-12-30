import CryptoKit
import Darwin
import Foundation
import WaylineApplication
import WaylineDomain
import Yams

/// Proxy providers stay native. Only rule sets require an immutable inline snapshot.
actor RuntimeProviders {
    typealias Fetch = @Sendable (URL, [NodeHeader]) async throws -> Data
    private let fetch: Fetch
    private var cache = [Data: (until: Date, data: Data)]()

    init(fetch: @escaping Fetch = { try await SubscriptionHTTP.download($0, providerHeaders: $1).data }) {
        self.fetch = fetch
    }

    func stage(_ doc: SourceDocument, plan: EffectiveConfiguration, root: URL,
               origin: @Sendable () throws -> URL) async throws -> SourceDocument {
        let selected = try plan.resources(in: doc)
        var result = doc
        var budget = SubscriptionPayload.byteLimit
        if let pools = selected[.proxyProviders], pools.contains(where: { $0.type != "inline" }) {
            let base = root.appending(path: doc.id.uuidString)
            if pools.contains(where: { $0.type == "http" }) {
                // Only the saved subscription address can grant its original rows
                // local access. Never forward a private path or query.
                if !doc.local, let address = try? origin() {
                    var authority = URLComponents()
                    authority.scheme = address.scheme
                    authority.host = address.host
                    authority.port = address.port
                    result.providerOrigin = authority.string
                }
                try FileManager.default.createDirectory(at: base.appending(path: "ProviderCache"),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            // URL.path can shorten /private/var back to /var on macOS. Only
            // canonicalize the repository root, never a user-controlled child.
            guard let path = realpath(root.path, nil) else { throw Subscription.Failure.storage }
            defer { free(path) }
            result.providerDirectory = String(cString: path) + "/" + doc.id.uuidString
        }
        let kind = ResourceKind.ruleProviders
        for row in selected[kind] ?? [] where row.type != "inline" {
            try Task.checkCancellation()
            let key = row.key(kind)
            guard let definition = try SourceYAML.parse(row.yaml)[key], let mapping = definition.mapping,
                  Set(mapping.keys.compactMap(\.string)).count == mapping.count,
                  definition["path-in-bundle"] == nil, definition["age-secret-key"] == nil,
                  definition["format"]?.string != "mrs" else { throw Subscription.Failure.invalid }
            let payload: Node
            let cacheKey = Data(SHA256.hash(data: Data((doc.id.uuidString + doc.version.uuidString + row.yaml).utf8)))
            do {
                let data: Data
                switch row.type {
                case "file":
                    guard let raw = definition["path"]?.string, let path = RuleProviderSettings.normalizedPath(raw) else {
                        throw Subscription.Failure.invalid
                    }
                    data = try Self.read(root: root, id: doc.id, path: path)
                case "http":
                    data = try await remote(definition, key: cacheKey, origin: origin())
                default: throw Subscription.Failure.invalid
                }
                try Task.checkCancellation()
                guard data.count <= budget, let text = String(data: data, encoding: .utf8) else { throw Subscription.Failure.invalid }
                budget -= data.count
                if definition["format"]?.string == "text" {
                    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                    payload = Node(lines.filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("//") }
                        .map { Node($0, .implicit, .doubleQuoted) })
                } else {
                    let parsed = try SourceYAML.expanded(SourceYAML.parse(text))
                    let field = "payload"
                    guard parsed.mapping?.filter({ $0.key.string == field }).count == 1,
                          let rows = parsed[field] else { throw Subscription.Failure.invalid }
                    payload = rows
                }
            } catch {
                cache[cacheKey] = nil
                try Task.checkCancellation()
                guard let backup = definition["payload"], backup.sequence?.isEmpty == false else { throw error }
                payload = backup
            }
            guard payload.sequence?.isEmpty == false else {
                cache[cacheKey] = nil
                throw Subscription.Failure.invalid
            }
            // Preserve source identity and override semantics. Never pass transport
            // URLs, paths, headers or the original download proxy to the checker.
            let keep: Set<String> = ["behavior"]
            var inline = Node(mapping.filter { keep.contains($0.key.string ?? "") }.map { ($0.key, $0.value) })
            inline["type"] = "inline"
            inline["payload"] = payload
            let staged = try SourceYAML.row(kind, row.id, inline, provider: key)
            guard result[kind].indices.contains(row.id), result[kind][row.id].key(kind) == key else { throw SourceIssue.stale }
            result.resources[kind]?[row.id] = staged
        }
        return result
    }

    private func remote(_ definition: Node, key: Data, origin: URL) async throws -> Data {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        // A subscription may refresh its own resources. It cannot instruct the
        // host to contact a new origin or silently bypass a named download proxy.
        guard let url = subscriptionURL(definition["url"]?.string ?? ""), url.fragment == nil,
              url.scheme?.lowercased() == origin.scheme?.lowercased(),
              url.host?.lowercased() == origin.host?.lowercased(), port(url) == port(origin),
              (definition["proxy"]?.string ?? "").isEmpty else { throw Subscription.Failure.invalid }
        let headers = try definition["header"].map { NodeHeader.rows(try ProviderHTTP.read($0)) } ?? []
        cache = cache.filter { $0.value.until > .now }
        if let cached = cache[key] { return cached.data }
        let data = try await fetch(url, headers)
        let limit = definition["size-limit"]?.string.flatMap(Int.init) ?? 0
        guard data.count <= SubscriptionPayload.byteLimit, limit == 0 || data.count <= limit else { throw Subscription.Failure.tooLarge }
        let seconds = definition["interval"]?.string.flatMap(Int.init) ?? 0
        if cache.values.reduce(data.count, { $0 + $1.data.count }) > SubscriptionPayload.byteLimit { cache.removeAll() }
        let until = seconds > 0 ? Date.now.addingTimeInterval(Double(seconds)) : Date.distantFuture
        cache[key] = (until, data)
        return data
    }

    static func read(root: URL, id: UUID, path: String) throws -> Data {
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw Subscription.Failure.storage }
        defer { close(directory) }
        let fd = openat(directory, id.uuidString + "/Providers/" + path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Subscription.Failure.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= SubscriptionPayload.byteLimit else { throw Subscription.Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: SubscriptionPayload.byteLimit + 1), data.count == info.st_size else {
            throw Subscription.Failure.invalid
        }
        return data
    }
}
