import Foundation

@main @MainActor
enum LocalInstallTests {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let root = URL(fileURLWithPath: args[0])
        let app = root.appending(path: "Wayline.app")
        let service = root.appending(path: "Library")
        let data = root.appending(path: "Wayline")
        let files = FileManager.default
        try files.createDirectory(at: data, withIntermediateDirectories: false)
        try Data("example".utf8).write(to: data.appending(path: "settings.json"))
        let id = try LocalInstall.identity(app)
        let install = Array(args.dropFirst()) + [id]
        func run(_ values: [String], start: (URL) throws -> Void) throws {
            try LocalInstall.install(values, app: app, support: root, library: service, start: start)
        }
        var failed = false
        do {
            try run(install) { _ in
                failed = true
                throw CocoaError(.fileReadUnknown)
            }
            fatalError("expected rollback")
        } catch is LocalInstall.Failure {}
        let restored = try LocalInstall.identity(app)
        precondition(failed && id == restored)
        let backup = root.appending(path: "WaylineBuild/LocalBackup")
        for name in ["Previous-Wayline.zip", "Previous-Data.zip"] {
            let file = backup.appending(path: name)
            let attributes = try files.attributesOfItem(atPath: file.path)
            precondition(attributes[.posixPermissions] as? Int == 0o600)
            try UpdateArchive.run("/usr/bin/unzip", ["-tqq", file.path])
        }
        let helper = app.appending(path: "Contents/Helpers/WaylineHelper")
        let plist = app.appending(path: "Contents/Resources/local.wayline.helper.plist")
        try LocalInstall.checkService(app, binary: helper, plist: plist, leaf: args[3])
        do {
            try LocalInstall.checkService(app, binary: helper, plist: data.appending(path: "settings.json"), leaf: args[3])
            fatalError("accepted changed service")
        } catch is LocalInstall.Failure {}
        try run(install) { installed in
            let info = try Data(contentsOf: installed.appending(path: "Contents/Info.plist"))
            let values = try PropertyListSerialization.propertyList(from: info, format: nil) as! [String: Any]
            precondition(values["WaylineLocalBuild"] as? String == args[6])
            let version = values["CFBundleShortVersionString"] as! String
            precondition(version == args[4] && values["CFBundleVersion"] as? String == args[5])
            let receipt = Data(#"{"tag_name":"v99.0.0","draft":false,"prerelease":false,"assets":[{"name":"Wayline-99.0.0-100-Intel.dmg"}]}"#.utf8)
            guard case .installable = ReleaseCheck.evaluate(local: version, status: 200, data: receipt, chip: "Intel") else {
                fatalError("official update not detected")
            }
        }
        let changed = try LocalInstall.identity(app)
        let settings = try Data(contentsOf: data.appending(path: "settings.json"))
        precondition(changed != id && settings == Data("example".utf8))
        print("PASS isolated replacement, rollback, backup, service guard and upgrade comparison")
    }
}
