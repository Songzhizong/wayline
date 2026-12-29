import Darwin
import Foundation
import SQLite3
import WaylineDomain

/// Owned by TrafficHistory. SQL and user values never leave this module on failure.
enum TrafficStorageError: Error { case unavailable, invalid }

final class TrafficDatabase {
    private let handle: OpaquePointer
    init(file: URL?) throws {
        var path = ":memory:"
        if let file {
            let folder = file.deletingLastPathComponent()
            try PrivateFiles.directory(folder)
            // Foundation shortens /private/var to /var, which SQLite NOFOLLOW rejects.
            guard let absolute = realpath(folder.path, nil) else { throw TrafficStorageError.unavailable }
            defer { free(absolute) }
            path = String(cString: absolute) + "/" + file.lastPathComponent
            let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw TrafficStorageError.unavailable }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
                  fchmod(fd, 0o600) == 0 else { throw TrafficStorageError.invalid }
        }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK,
              let db else {
            sqlite3_close(db)
            throw TrafficStorageError.unavailable
        }
        handle = db
        // Derive only at query time. No additional domain index survives a history clear.
        let flagsForSite = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_DIRECTONLY
        guard sqlite3_create_function_v2(db, "traffic_site", 1, flagsForSite, nil, { context, _, args in
            guard let input = sqlite3_value_text(args?[0]) else { return }
            let host = String(cString: input)
            let site = RuleDomainScopes.bundled.domainSite(host) ?? ""
            sqlite3_result_text(context, site, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }, nil, nil, nil) == SQLITE_OK else { throw TrafficStorageError.unavailable }
        try run("PRAGMA temp_store=MEMORY; PRAGMA secure_delete=ON; PRAGMA trusted_schema=OFF;")
        let version = try number("PRAGMA user_version")
        guard try version == 1 || (version == 0 && (number("SELECT count(*) FROM sqlite_master")) == 0) else {
            throw TrafficStorageError.invalid
        }
        try run("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-2048;")
    }
    deinit { sqlite3_close(handle) }

    func releaseCache() {
        sqlite3_db_release_memory(handle)
    }

    // Only interrupt reads. A cancelled view must never interrupt a subsequent writer.
    func observeCancellation(_ active: Bool) {
        if active {
            sqlite3_progress_handler(handle, 4096, { _ in Task.isCancelled ? 1 : 0 }, nil)
        } else {
            sqlite3_progress_handler(handle, 0, nil, nil)
        }
    }

    func run(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw TrafficStorageError.unavailable }
    }

    func prepare(_ sql: String) throws -> Statement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw TrafficStorageError.unavailable
        }
        return Statement(statement)
    }

    func number(_ sql: String) throws -> Int {
        let s = try prepare(sql)
        guard try s.next() else { throw TrafficStorageError.invalid }
        return s.int(0)
    }

    final class Statement {
        private let ptr: OpaquePointer
        init(_ ptr: OpaquePointer) { self.ptr = ptr }
        deinit { sqlite3_finalize(ptr) }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(ptr, i)) }
        func string(_ i: Int32) -> String { sqlite3_column_text(ptr, i).map { String(cString: $0) } ?? "" }
        func bind(_ values: [String]) throws {
            sqlite3_reset(ptr)
            for (i, text) in values.enumerated() {
                guard sqlite3_bind_text(ptr, Int32(i + 1), text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                    throw TrafficStorageError.invalid
                }
            }
        }
        func next() throws -> Bool {
            switch sqlite3_step(ptr) {
            case SQLITE_ROW: true
            case SQLITE_DONE: false
            case SQLITE_INTERRUPT: throw CancellationError()
            default: throw TrafficStorageError.unavailable
            }
        }
    }
}
