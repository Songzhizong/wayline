import Darwin
import Foundation
import CryptoKit

/// A replacement at the same path does not own the old process's lease.
public struct InstalledFile: Sendable {
    private let path: String
    private let device: dev_t
    private let inode: ino_t
    public let installationID: UUID

    public init(path: String) {
        self.path = path
        var original = stat()
        _ = lstat(path, &original)
        device = original.st_dev
        inode = original.st_ino
        let birth = original.st_birthtimespec
        let key = "\(inode)/\(birth.tv_sec)/\(birth.tv_nsec)"
        let bytes = SHA256.hash(data: Data(key.utf8))
        installationID = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    public var isOriginal: Bool {
        var current = stat()
        return inode != 0 && lstat(path, &current) == 0 &&
            current.st_mode & S_IFMT == S_IFREG &&
            current.st_dev == device && current.st_ino == inode
    }
}
