import CryptoKit
import os
import Darwin
import Foundation
import WaylineApplication
import WaylineDomain

extension MaintenanceFiles: AppLogRepository {
    private var logs: URL { root.appending(path: "Logs") }
    struct LogIndex: Sendable {
        struct Snapshot: Sendable {
            let inode: UInt64
            let modified: timespec
            let files: [Segment]
        }
        let cached = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)

        func load(_ fd: Int32) -> [Segment]? {
            var dir = stat()
            guard fstat(fd, &dir) == 0, let existing = cached.withLock({ $0 }),
                  existing.inode == dir.st_ino, existing.modified.tv_sec == dir.st_mtimespec.tv_sec,
                  existing.modified.tv_nsec == dir.st_mtimespec.tv_nsec else { return nil }
            // Directory timestamps do not change on append. Validate sizes and file kinds under flock.
            for file in existing.files {
                var entry = stat()
                guard fstatat(fd, file.name, &entry, AT_SYMLINK_NOFOLLOW) == 0, entry.st_mode & S_IFMT == S_IFREG,
                      entry.st_nlink == 1, entry.st_ino == file.inode, entry.st_size == file.bytes else { return nil }
            }
            return existing.files
        }

        func store(_ files: [Segment], _ fd: Int32) {
            var dir = stat()
            guard fstat(fd, &dir) == 0 else { return }
            let snapshot = Snapshot(inode: dir.st_ino, modified: dir.st_mtimespec, files: files)
            cached.withLock { $0 = snapshot }
        }
    }

    struct Segment: Sendable {
        let name: String
        let url: URL
        let day: String
        let index: Int
        let bytes: Int
        let inode: UInt64
    }

    // Lock the directory itself so separate Wayline instances agree on rotation and clearing.
    private func withLogs<T>(create: Bool, _ body: ([Segment], Int32) throws -> T) throws -> T {
        let fm = FileManager.default
        if create && !fm.fileExists(atPath: logs.path) {
            try fm.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(logs.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if !create && errno == ENOENT { return try body([], -1) }
            throw CocoaError(.fileReadNoPermission)
        }
        return try PrivateFiles.withDirectoryLock(fd, wait: .milliseconds(250), busy: CocoaError(.fileLocking)) {
            try body(segments(in: fd, useCache: create), fd)
        }
    }

    private func segments(in fd: Int32, useCache: Bool) throws -> [Segment] {
        if useCache, let cached = logIndex.load(fd) { return cached }
        let urls = try FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)
        let pattern = /wayline-([0-9]{4}-[0-9]{2}-[0-9]{2})(?:-([0-9]{6}))?\.log/
        let segments = try urls.compactMap { url -> Segment? in
            let name = url.lastPathComponent
            guard let match = name.wholeMatch(of: pattern) else { return nil }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
            return Segment(name: name, url: url, day: String(match.1), index: match.2.flatMap { Int($0) } ?? 0,
                           bytes: Int(info.st_size), inode: info.st_ino)
        }.sorted { ($0.day, $0.index) < ($1.day, $1.index) }
        return segments
    }

    public func clearLogs() throws {
        try withLogs(create: false) { files, _ in
            logIndex.cached.withLock { $0 = nil }
            for file in files { try FileManager.default.removeItem(at: file.url) }
        }
    }

    public func maintainLogs(preferences: AdvancedSettings, now: Date = .now) throws {
        guard preferences.autoCleanup else { return }
        _ = try appendLogs([], preferences: preferences, now: now)
    }

    public func record(_ event: Event, preferences: AdvancedSettings, now: Date = .now) throws {
        guard event.level.allowed(by: preferences.appLevel) else { return }
        let record = AppLogRecord(event, date: now, session: UUID(), operation: UUID())
        _ = try appendLogs([record], preferences: preferences, now: now)
    }

    public func appendLogs(_ records: [AppLogRecord], preferences: AdvancedSettings, now: Date) throws -> Bool {
        guard preferences.saveToDisk else { return false }
        guard preferences.isValid else { throw CocoaError(.fileWriteUnknown) }
        let lines = try records.filter { record in
            switch record.content {
            case .application: record.level.allowed(by: preferences.appLevel)
            case .mihomo: preferences.saveKernelLogs && record.level.allowed(by: preferences.kernelLevel)
            }
        }.map { try WireLine($0).encoded() }
        let cutoff = String(now.addingTimeInterval(-Double(preferences.retentionDays - 1) * 86400).ISO8601Format().prefix(10))
        let limit = preferences.maxSizeMB * 1024 * 1024
        return try withLogs(create: !lines.isEmpty) { files, directory in
            // Revalidate the directory once per batch. Cache the current segment and size under the lock.
            var total = files.reduce(0) { $0 + $1.bytes }
            var segments = files
            var cleaned = false
            func clean() throws {
                guard preferences.autoCleanup else { return }
                var removed = 0
                for oldest in segments {
                    guard oldest.day < cutoff || total > limit else { break }
                    try FileManager.default.removeItem(at: oldest.url)
                    total -= oldest.bytes
                    removed += 1
                }
                if removed > 0 {
                    segments.removeFirst(removed)
                    cleaned = true
                }
            }
            var index = 0
            while index < lines.count {
                let day = lines[index].day
                let last = segments.last { $0.day == day }
                guard preferences.autoCleanup || total + lines[index].bytes.count <= limit else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                let maximum = min(1024 * 1024, limit / 4)
                let rotate = (last?.bytes ?? 0) + lines[index].bytes.count + 1 > maximum
                let number = (last?.index ?? 0) + (rotate ? 1 : 0)
                guard number <= 999999 else { throw CocoaError(.fileWriteOutOfSpace) }
                let suffix = number == 0 ? "" : String(format: "-%06d", number)
                let url = logs.appending(path: "wayline-\(day)\(suffix).log")
                let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
                let size = Int(info.st_size)
                var batch = Data()
                if size > 0 {
                    try handle.seek(toOffset: UInt64(size - 1))
                    // A partial write must never become the prefix of the next valid event.
                    if try handle.read(upToCount: 1)?.first != 10 { batch.append(10) }
                }
                let start = index
                while index < lines.count, lines[index].day == day {
                    let length = batch.count + lines[index].bytes.count
                    if size + length > maximum || (!preferences.autoCleanup && total + length > limit) { break }
                    batch.append(lines[index].bytes)
                    index += 1
                }
                guard index > start else { throw CocoaError(.fileWriteOutOfSpace) }
                try handle.write(contentsOf: batch)
                total += batch.count
                let updated = Segment(name: url.lastPathComponent, url: url, day: day, index: number, bytes: size + batch.count, inode: info.st_ino)
                // Enumerated and constructed URLs can differ in representation.
                // The locked directory and single-link check make inode identity unambiguous.
                if let slot = segments.lastIndex(where: { $0.inode == info.st_ino }) {
                    segments[slot] = updated
                } else {
                    segments.append(updated)
                    segments.sort { ($0.day, $0.index) < ($1.day, $1.index) }
                }
            }
            // Do not discard older logs to make room for an append which then fails.
            try clean()
            if directory >= 0 { logIndex.store(segments, directory) }
            return cleaned
        }
    }

    public func history(before: Date? = nil, limit: Int = 10_000, cursor: LogCursor? = nil,
                        cancelled: @Sendable () -> Bool = { false }) throws -> AppLogHistory {
        let count = min(max(1, limit), 10_000)
        let consumed = cursor?.consumed ?? 0
        if cancelled() { throw CancellationError() }
        // Decode the fixed byte snapshot after releasing the directory lock.
        let files = try withLogs(create: false) { files, _ in files }
        let reader = WireLine.Reader()
        var records = [AppLogRecord]()
        var skipped = false
        let endDay = before.map { String($0.ISO8601Format().prefix(10)) }
        var next: LogCursor?
        var boundary = cursor
        for file in files.reversed() {
            if cancelled() { throw CancellationError() }
            if let endDay, file.day > endDay { continue }
            if let boundary, (file.day, file.index) > (boundary.day, boundary.segment) { continue }
            let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_ino == file.inode, info.st_size >= file.bytes else {
                throw CocoaError(.fileReadNoPermission)
            }
            var offset = file.bytes
            if let mark = boundary {
                guard mark.day == file.day, mark.segment == file.index, mark.inode == info.st_ino,
                      (0...offset).contains(mark.offset) else { throw CocoaError(.fileReadUnknown) }
                offset = mark.offset
                boundary = nil
            }
            var carry = Data()
            while offset > 0 {
                if cancelled() { throw CancellationError() }
                let length = min(offset, 64 * 1024)
                offset -= length
                try handle.seek(toOffset: UInt64(offset))
                guard var chunk = try handle.read(upToCount: length), chunk.count == length else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                chunk.append(carry)
                let start = offset == 0 ? 0 : (chunk.firstIndex(of: 10).map { $0 + 1 } ?? chunk.count)
                carry = chunk.prefix(min(start, WireLine.maxBytes))
                if start > WireLine.maxBytes { skipped = true }
                for line in chunk[start...].split(separator: 10).reversed() {
                    guard let record = reader.decode(line) else { skipped = true; continue }
                    if let before, record.date > before { continue }
                    if records.count == count {
                        return AppLogHistory(newestFirst: records, cursor: next, skipped: skipped, consumed: consumed)
                    }
                    records.append(record)
                    if records.count == count {
                        next = LogCursor(day: file.day, segment: file.index, offset: offset + line.startIndex,
                                         consumed: consumed + count, inode: info.st_ino)
                    }
                }
            }
        }
        guard boundary == nil else { throw CocoaError(.fileReadUnknown) }
        return AppLogHistory(newestFirst: records, cursor: nil, skipped: skipped, consumed: consumed)
    }
}

private struct WireLine: Codable {
    static let maxBytes = 32 * 1024
    let message: String?
    let v: Int
    let time, level, category: String
    let event: String
    let session, operation: UUID
    let resource: UUID?
    let reason: LogReason?
    private static let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    init(_ record: AppLogRecord) {
        time = Self.format.format(record.date)
        level = String(describing: record.level)
        category = String(describing: record.category)
        switch record.content {
        case .application(let value):
            v = 2
            event = value.rawValue
            message = nil
        case .mihomo(_, let text):
            v = 3
            event = "mihomo"
            message = text
        }
        session = record.session ?? UUID()
        operation = record.operation ?? UUID()
        reason = record.reason
        resource = record.resource.map { id in
            // Only random internal UUIDs are fingerprinted, never a name, URL or address.
            let digest = SHA256.hash(data: Data(("wayline-log-v2/" + id.uuidString).utf8))
            return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        }
    }

    func encoded() throws -> (day: String, bytes: Data) {
        var bytes = try JSONEncoder().encode(self)
        bytes.append(10)
        return (String(time.prefix(10)), bytes)
    }

    struct Reader {
        private let decoder = JSONDecoder()

        func decode(_ line: Data) -> AppLogRecord? {
            guard line.count <= WireLine.maxBytes else { return nil }
            if line.first == 123 {
                guard let value = try? decoder.decode(WireLine.self, from: line),
                      let date = parse(value.time) else { return nil }
                if value.v == 3, value.event == "mihomo",
                   let message = value.message, message.utf8.count <= 4096,
                   let level = LogLevel.allCases.first(where: { String(describing: $0) == value.level }) {
                    let record = AppLogRecord(mihomo: message, level: level, date: date, session: value.session)
                    return value.category == String(describing: record.category) ? record : nil
                }
                guard value.v == 2, value.message == nil,
                      let event = ApplicationEvent(rawValue: value.event),
                      value.level == String(describing: event.level), value.category == String(describing: event.category) else { return nil }
                if case .http(let code) = value.reason, !(100...599).contains(code) { return nil }
                return AppLogRecord(event, date: date, session: value.session, operation: value.operation,
                                    resource: value.resource, reason: value.reason)
            }
            let parts = String(decoding: line, as: UTF8.self).split(separator: " ")
            guard parts.count == 3, let event = ApplicationEvent(rawValue: String(parts[2])),
                  parts[1] == String(describing: event.level), let date = parse(String(parts[0])) else { return nil }
            return AppLogRecord(event, date: date, session: nil, operation: nil)
        }

        private let timestamp = /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{3})?Z/

        private func parse(_ stamp: String) -> Date? {
            guard stamp.wholeMatch(of: timestamp) != nil else { return nil }
            return try? Date.ISO8601FormatStyle(includingFractionalSeconds: stamp.contains(".")).parse(stamp)
        }
    }
}
