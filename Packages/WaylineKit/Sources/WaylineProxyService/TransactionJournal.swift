import CryptoKit
import Darwin
import Foundation
import OSLog

/// Store the actual property list, including the distinction between a missing and empty dictionary.
extension ProxySnapshot: Codable {
    private enum Keys: CodingKey { case present, enabled, configuration }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        present = try fields.decode(Bool.self, forKey: .present)
        enabled = try fields.decode(Bool.self, forKey: .enabled)
        if let data = try fields.decodeIfPresent(Data.self, forKey: .configuration) {
            guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any] else { throw ProxyTransactionError.journal }
            configuration = dictionary
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(present, forKey: .present)
        try fields.encode(enabled, forKey: .enabled)
        if let configuration {
            try fields.encode(PropertyListSerialization.data(
                fromPropertyList: configuration, format: .binary, options: 0
            ), forKey: .configuration)
        }
    }
}

struct TransactionRecord: Codable {
    enum Phase: String, Codable { case prepared, active, restoring }
    struct Entry: Codable {
        let original: ProxySnapshot
        let intent: ProxySnapshot
        var confirmed: ProxySnapshot?
    }

    var version = 1
    let session: UUID
    var generation = UUID()
    let plan: ProxyPlan
    var services: [String: Entry]
    var phase = Phase.prepared
    // Older v1 records have no result until the first service is retired.
    enum Change: String, Codable { case proxy, bypass }
    var change: Change?
}

/// The caller supplies a trusted parent. The lock file stays in place across atomic journal replacements.
struct TransactionJournal {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("recovery.plist") }

    private func systemFailure(_ operation: StaticString) -> ProxyTransactionError {
        let code = errno
        proxyTransactionLog.error("Proxy journal \(operation, privacy: .public) failed errno=\(code, privacy: .public)")
        return .journal
    }

    var pending: Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 || errno != ENOENT
    }

    func exclusive(_ body: () throws -> Void) throws {
        let path = directory.path
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw systemFailure("mkdir") }
        let parent = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw systemFailure("open-directory") }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw ProxyTransactionError.journal
        }
        let lock = openat(parent, "transaction.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, 0o600)
        guard lock >= 0 else { throw systemFailure("lock") }
        defer { close(lock) }
        try body()
    }

    func load() throws -> TransactionRecord {
        do {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600,
                  info.st_size <= 16 << 20 else { throw ProxyTransactionError.journal }
            let contents = try Data(contentsOf: file)
            let payload = contents.dropFirst(32)
            guard contents.prefix(32).elementsEqual(SHA256.hash(data: payload)) else {
                throw ProxyTransactionError.journal
            }
            let record = try PropertyListDecoder().decode(TransactionRecord.self, from: Data(payload))
            guard record.version == 1, !record.services.isEmpty else { throw ProxyTransactionError.journal }
            return record
        } catch {
            let code = (error as NSError).code
            proxyTransactionLog.error("Proxy journal read or validation failed code=\(code, privacy: .public)")
            throw ProxyTransactionError.journal
        }
    }

    func save(_ record: TransactionRecord?) throws {
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw systemFailure("open-directory") }
        defer { close(parent) }
        if let record {
            let data = try PropertyListEncoder().encode(record)
            guard data.count + 32 <= 16 << 20 else { throw ProxyTransactionError.journal }
            let temporary = file.path + ".new"
            _ = unlink(temporary)
            let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw systemFailure("create") }
            defer { close(fd); unlink(temporary) }
            let contents = Data(SHA256.hash(data: data)) + data
            let written = contents.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard written >= 0 else { throw systemFailure("write") }
            guard written == contents.count else {
                proxyTransactionLog.error("Proxy journal short write")
                throw ProxyTransactionError.journal
            }
            guard fsync(fd) == 0 else { throw systemFailure("sync") }
            guard rename(temporary, file.path) == 0 else { throw systemFailure("rename") }
        } else if unlink(file.path) != 0 { throw systemFailure("unlink") }
        guard fsync(parent) == 0 else { throw systemFailure("sync-directory") }
    }
}
