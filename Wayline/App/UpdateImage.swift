import Foundation

enum UpdateImage {
    static func extract(diskImage: URL, tag: String, image: String, directory: URL,
                        appRequirement: String, imageRequirement: String) throws -> URL {
        try UpdateArchive.run("/usr/bin/codesign", ["--verify", "--strict", "-R=" + imageRequirement, diskImage.path])
        let mount = directory.appending(path: "mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        try UpdateArchive.run("/usr/bin/hdiutil", ["attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, diskImage.path])
        var mounted = true
        defer {
            if mounted { try? UpdateArchive.run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path]) }
        }
        let candidate = directory.appending(path: "Wayline.app")
        try UpdateArchive.run("/usr/bin/ditto", [mount.appending(path: "Wayline.app").path, candidate.path])
        try UpdateArchive.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--all-architectures", "-R=" + appRequirement, candidate.path])
        guard let bundle = Bundle(url: candidate),
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              tag == "v" + version else { throw CocoaError(.fileReadCorruptFile) }
        let chip = image.hasSuffix("-Intel.dmg") ? "Intel" : "Apple-Silicon"
        guard image == "Wayline-\(version)-\(chip).dmg" || image == "Wayline-\(version)-\(build)-\(chip).dmg",
              let executable = bundle.executablePath else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try UpdateArchive.run("/usr/bin/lipo", [executable, "-verify_arch", chip == "Intel" ? "x86_64" : "arm64"])
        try UpdateArchive.run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path])
        mounted = false
        return candidate
    }
}
