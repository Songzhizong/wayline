import Foundation
import WaylineSystemProxy
import WaylineApplication

enum OnlineUpdate {
    // The app pins both the outer disk image and the copied application to the
    // certificate of the running process, independently of GitHub metadata.
    static func download(tag: String, image: String, directory: URL,
                         progress: @escaping @Sendable (Int?) -> Void) async throws {
        let endpoint = WaylineReleases.page.appending(path: "download").appending(component: tag).appending(component: image)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let (values, events) = AsyncThrowingStream<Int, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let delegate = UpdateDownload(destination: directory.appending(path: "Update.dmg"), events: events)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        session.downloadTask(with: endpoint).resume()
        var previous: Int?
        for try await percent in values where percent != previous {
            previous = percent
            progress(percent)
        }
        try Task.checkCancellation()
    }

    static func extract(tag: String, image: String, diskImage: URL, directory: URL) throws -> URL {
        try UpdateImage.extract(diskImage: diskImage, tag: tag, image: image, directory: directory,
                           appRequirement: HelperIdentity.requirement(client: true),
                           imageRequirement: HelperIdentity.diskImageRequirement())
    }

    static func replace(_ destination: URL, with staged: URL, setup: SetupRecord?, service: UUID?,
                        sync: UpdateLaunch.CoreSync? = nil) throws {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do /bin/sleep 1; done; shift; exec /usr/bin/open "$@""#, "relaunch", String(getpid())]
            + UpdateLaunch.arguments(for: destination, service: service)
        var transferred: SetupMode?
        do {
            try sync?.run(in: destination)
            let next = InstalledFile(path: destination.path).installationID
            transferred = try setup?.transfer(to: next, reusingService: service != nil)
            try launcher.run()
        } catch {
            if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) != 0 {
                throw CocoaError(.fileWriteUnknown)
            }
            if let transferred { try setup?.finish(transferred) }
            try sync?.run(in: destination)
            throw error
        }
    }
}

private final class UpdateDownload: NSObject, URLSessionDownloadDelegate {
    let destination: URL
    let events: AsyncThrowingStream<Int, Error>.Continuation

    init(destination: URL, events: AsyncThrowingStream<Int, Error>.Continuation) {
        self.destination = destination
        self.events = events
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite total: Int64) {
        guard total > 0 else { return }
        events.yield(min(100, Int(Double(totalBytesWritten) / Double(total) * 100)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try FileManager.default.moveItem(at: location, to: destination)
            events.finish()
        } catch { events.finish(throwing: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { events.finish(throwing: error) }
    }
}
