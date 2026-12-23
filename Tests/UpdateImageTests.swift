import Foundation

@main enum UpdateImageTests {
    static func main() throws {
        let arguments = CommandLine.arguments
        let diskImage = URL(fileURLWithPath: arguments[1])
        let leaf = arguments[2]
        let name = diskImage.lastPathComponent
        let tag = "v" + name.components(separatedBy: "-")[1]
        let pin = " and certificate leaf = H\"\(leaf)\""
        let app = "identifier \"local.wayline.app\"" + pin
        let dmg = "identifier \"local.wayline.image\"" + pin
        func extract(_ release: String, _ appRequirement: String, _ imageRequirement: String) throws {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appending(path: UUID().uuidString)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: directory) }
            _ = try UpdateImage.extract(diskImage: diskImage, tag: release, image: name, directory: directory,
                                        appRequirement: appRequirement, imageRequirement: imageRequirement)
        }
        try extract(tag, app, dmg)
        for (release, application, image) in [(tag, app, app), (tag, dmg, dmg), ("v0.0.0-invalid", app, dmg)] {
            do {
                try extract(release, application, image)
                fatalError("Unexpected image accepted")
            } catch is CocoaError {}
        }
        print("PASS signed image, architecture, app identity and release version")
    }
}
