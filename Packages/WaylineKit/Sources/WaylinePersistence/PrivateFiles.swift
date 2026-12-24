import Foundation
import WaylineDomain

enum PrivateFiles {
    static func unlockAndClose(_ fd: Int32) {
        // A concurrent spawn can retain the open file until exec, even with O_CLOEXEC.
        // Release the lock at the end of the transaction, before closing our descriptor.
        flock(fd, LOCK_UN)
        close(fd)
    }

    // Takes ownership of the directory descriptor. Only log operations wait for a writer.
    static func withDirectoryLock<T>(_ fd: Int32, wait: Duration = .zero, busy: any Error,
                                     _ body: () throws -> T) throws -> T {
        let deadline = ContinuousClock.now + wait
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else {
                close(fd)
                throw busy
            }
            usleep(5_000)
        }
        defer { unlockAndClose(fd) }
        return try body()
    }

    static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        guard fchmod(fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }

    // Create with restricted permissions before writing even the first byte.
    static func write(_ bytes: Data, to url: URL, replace: Bool = true, createParent: Bool = true) throws {
        let parent = url.deletingLastPathComponent()
        if createParent { try directory(parent) }
        let tmp = parent.appending(path: ".write-" + UUID().uuidString)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlink(tmp.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.close()
        let status = replace ? rename(tmp.path, url.path) : link(tmp.path, url.path)
        guard status == 0 else { throw CocoaError(errno == EEXIST ? .fileWriteFileExists : .fileWriteUnknown) }
    }
}

struct SourceFiles: SubscriptionSecrets {
    let directory: URL
    func file(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString)/source.json") }
    func replace(_ data: Data, id: UUID) throws { try PrivateFiles.write(data, to: file(id)) }
    func insert(_ data: Data, id: UUID) throws {
        try PrivateFiles.directory(directory)
        try PrivateFiles.write(data, to: file(id), replace: false)
    }
    func read(_ id: UUID) throws -> Data { try Data(contentsOf: file(id)) }
    func delete(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: file(id)) }
        catch CocoaError.fileNoSuchFile {}
    }
}

struct ProxyFiles: ProxyCredentialStorage {
    let root: URL
    func file(_ id: UUID) -> URL { root.appending(path: "Credentials/\(id.uuidString).json") }
    func add(_ data: Data, id: UUID) throws {
        try PrivateFiles.write(data, to: file(id), replace: false)
    }
    func read(_ id: UUID, interactive: Bool) throws -> Data {
        do { return try Data(contentsOf: file(id)) }
        catch CocoaError.fileReadNoSuchFile { throw CredentialFailure.missing }
        catch { throw CredentialFailure.unavailable }
    }
    func remove(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: file(id)) }
        catch CocoaError.fileNoSuchFile {}
    }
}
