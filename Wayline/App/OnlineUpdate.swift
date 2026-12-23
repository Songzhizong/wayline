import Foundation
import WaylineSystemProxy

enum OnlineUpdate {
    // The app pins both the outer disk image and the copied application to the
    // certificate of the running process, independently of GitHub metadata.
    static func stage(tag: String, image: String, directory: URL) async throws -> URL {
        let endpoint = WaylineReleases.page.appending(path: "download").appending(component: tag).appending(component: image)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (download, response) = try await session.download(from: endpoint)
        defer { try? FileManager.default.removeItem(at: download) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let diskImage = directory.appending(path: "Update.dmg")
        try FileManager.default.moveItem(at: download, to: diskImage)
        return try UpdateImage.extract(diskImage: diskImage, tag: tag, image: image, directory: directory,
                           appRequirement: HelperIdentity.requirement(client: true),
                           imageRequirement: HelperIdentity.diskImageRequirement())
    }

    static func replace(_ destination: URL, with staged: URL, resumeSystem: UUID?) throws {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do /bin/sleep 1; done; shift; exec /usr/bin/open "$@""#, "relaunch", String(getpid()), destination.path]
        if let resumeSystem { launcher.arguments?.append(contentsOf: ["--args", "-WaylineResumeSystem", resumeSystem.uuidString]) }
        do { try launcher.run() } catch {
            if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) != 0 {
                throw CocoaError(.fileWriteUnknown)
            }
            throw error
        }
    }
}
