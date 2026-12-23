import Foundation

@main enum UpdateArchiveTests {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "Wayline.app")
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: app)
        let id = Bundle(url: app)?.bundleIdentifier
        guard let id, ["local.wayline.app", "local.wayline.app.dev"].contains(id) else { throw CocoaError(.fileReadCorruptFile) }
        let output = root.appending(path: "Previous-Wayline.zip")
        try Data("previous".utf8).write(to: output)
        try UpdateArchive.save(app: app, root: root, requirement: "identifier \"\(id)\"")
        let attrs = try files.attributesOfItem(atPath: output.path)
        guard attrs[.posixPermissions] as? Int == 0o600 else { throw CocoaError(.fileWriteNoPermission) }
        let before = try Data(contentsOf: output, options: .mappedIfSafe)
        try Data("tampered".utf8).write(to: app.appending(path: "Contents/Info.plist"))
        do {
            try UpdateArchive.save(app: app, root: root, requirement: "identifier \"\(id)\"")
            fatalError("unsigned replacement accepted")
        } catch is CocoaError {}
        let names = try files.contentsOfDirectory(atPath: root.path)
        guard Set(names) == ["Wayline.app", "Previous-Wayline.zip"],
              try Data(contentsOf: output) == before else { throw CocoaError(.fileWriteUnknown) }
        print("PASS signed ZIP replacement, private permissions and retained backup after signature failure")
    }
}
