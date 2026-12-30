import Darwin
import Foundation
import WaylineApplication
import WaylineDomain

/// Only bind source directories. The native providers own all external reads.
enum RuntimeProviders {
    static func stage(_ doc: SourceDocument, plan: EffectiveConfiguration, root: URL) throws -> SourceDocument {
        try Task.checkCancellation()
        let selected = try plan.resources(in: doc)
        var result = doc
        let pools = (selected[.proxyProviders] ?? []) + (selected[.ruleProviders] ?? [])
        if pools.contains(where: { $0.type != "inline" }) {
            let base = root.appending(path: doc.id.uuidString)
            if pools.contains(where: { $0.type == "http" }) {
                try FileManager.default.createDirectory(at: base.appending(path: "ProviderCache"),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            // URL.path can shorten /private/var back to /var on macOS. Only
            // canonicalize the repository root, never a user-controlled child.
            guard let path = realpath(root.path, nil) else { throw Subscription.Failure.storage }
            defer { free(path) }
            result.providerDirectory = String(cString: path) + "/" + doc.id.uuidString
        }
        return result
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
              info.st_size >= 0, info.st_size <= SubscriptionPayload.byteLimit else { throw Subscription.Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: SubscriptionPayload.byteLimit + 1) ?? Data()
        guard data.count == info.st_size else {
            throw Subscription.Failure.invalid
        }
        return data
    }
}
