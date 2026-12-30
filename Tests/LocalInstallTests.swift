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
        let chip = args[2] == "arm64" ? "Apple-Silicon" : "Intel"
        let pin = " and certificate leaf = H\"\(args[3])\""
        func verifyImage(_ name: String) throws {
            let stage = root.appending(path: UUID().uuidString)
            try files.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: stage) }
            _ = try UpdateImage.extract(diskImage: URL(fileURLWithPath: args[1]), tag: "v" + args[4],
                image: name, directory: stage, appRequirement: "identifier \"local.wayline.app\"" + pin,
                imageRequirement: "identifier \"local.wayline.image\"" + pin)
        }
        try verifyImage("Wayline-\(args[4])-\(chip).dmg")
        do {
            try verifyImage("Wayline-\(args[4])-0\(args[5])-\(chip).dmg")
            fatalError("accepted mismatched build")
        } catch CocoaError.fileReadCorruptFile {}
        let original = SetupRecord(root: data, installation: InstalledFile(path: app.path).installationID)
        try original.finish(.system)
        let serviceID = UUID()
        try serviceID.uuidString.write(to: root.appending(path: "expected-id"), atomically: true, encoding: .utf8)
        let launch = UpdateLaunch.arguments(for: app, service: serviceID)
        precondition(launch == [app.path, "--args", "-WaylineUpdateService", serviceID.uuidString])
        precondition(UpdateLaunch.matchesService(launch, installed: serviceID))
        precondition(!UpdateLaunch.matchesService(launch, installed: UUID()))
        precondition(!UpdateLaunch.matchesService(launch, installed: nil))
        precondition(!UpdateLaunch.matchesService(["-WaylineResumeSystem", serviceID.uuidString], installed: UUID()))
        precondition(UpdateLaunch.arguments(for: app, service: nil) == [app.path])
        let binary = service.appending(path: "Wayline/WaylineHelper")
        let core = service.appending(path: "Wayline/WaylineCore")
        let plist = service.appending(path: "LaunchDaemons/local.wayline.helper.plist")
        for (source, target) in [("Contents/Helpers/WaylineHelper", binary),
                                  ("Contents/Helpers/WaylineCore", core),
                                  ("Contents/Resources/local.wayline.helper.plist", plist)] {
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: app.appending(path: source), to: target)
        }
        func run(_ values: [String], start: (URL) throws -> Void) throws {
            try LocalInstall.install(values, app: app, support: root, library: service, serviceInstallation: { serviceID }) {
                installed, expected in
                let next = SetupRecord(root: data, installation: InstalledFile(path: installed.path).installationID)
                precondition(expected == serviceID && next.completed == .system && original.completed == nil)
                try start(installed)
            }
        }
        let oldCore = try Data(contentsOf: core)
        var failed = false
        do {
            try run(install) { installed in
                let synced = try Data(contentsOf: core)
                let bundled = try Data(contentsOf: installed.appending(path: "Contents/Helpers/WaylineCore"))
                precondition(synced == bundled && synced != oldCore)
                failed = true
                throw CocoaError(.fileReadUnknown)
            }
            fatalError("expected rollback")
        } catch is LocalInstall.Failure {}
        let restoredCore = try Data(contentsOf: core)
        precondition(restoredCore == oldCore)
        let restored = try LocalInstall.identity(app)
        precondition(failed && id == restored && original.completed == .system)
        let backup = root.appending(path: "WaylineBuild/LocalBackup")
        for name in ["Previous-Wayline.zip", "Previous-Data.zip"] {
            let file = backup.appending(path: name)
            let attributes = try files.attributesOfItem(atPath: file.path)
            precondition(attributes[.posixPermissions] as? Int == 0o600)
            try UpdateArchive.run("/usr/bin/unzip", ["-tqq", file.path])
        }
        let helper = app.appending(path: "Contents/Helpers/WaylineHelper")
        let needsUpdate = try LocalInstall.checkService(app, binary: helper, plist: plist, leaf: args[3])
        precondition(!needsUpdate)
        try files.removeItem(at: core)
        do {
            try LocalInstall.checkService(app, binary: binary, plist: plist, leaf: args[3])
            fatalError("accepted legacy installation without managed core")
        } catch is LocalInstall.Failure {}
        try files.copyItem(at: helper, to: core)
        do {
            try LocalInstall.checkService(app, binary: binary, plist: plist, leaf: args[3])
            fatalError("accepted wrong managed core identity")
        } catch is LocalInstall.Failure {}
        try files.removeItem(at: core)
        try files.copyItem(at: app.appending(path: "Contents/Helpers/WaylineCore"), to: core)
        do {
            try LocalInstall.checkService(app, binary: helper, plist: data.appending(path: "settings.json"), leaf: args[3])
            fatalError("accepted changed service")
        } catch is LocalInstall.Failure {}
        try run(install) { installed in
            let synchronized = try Data(contentsOf: core)
            let bundled = try Data(contentsOf: installed.appending(path: "Contents/Helpers/WaylineCore"))
            precondition(synchronized == bundled && synchronized != oldCore)
            let info = try Data(contentsOf: installed.appending(path: "Contents/Info.plist"))
            let values = try PropertyListSerialization.propertyList(from: info, format: nil) as! [String: Any]
            precondition(values["WaylineLocalBuild"] as? String == args[6])
            let version = values["CFBundleShortVersionString"] as! String
            precondition(version == args[4] && values["CFBundleVersion"] as? String == args[5])
            let current = Data(#"{"tag_name":"v0.3.0","draft":false,"prerelease":false}"#.utf8)
            precondition(ReleaseCheck.evaluate(local: version, status: 200, data: current) == .current)
            let receipt = Data(#"{"tag_name":"v99.0.0","draft":false,"prerelease":false,"assets":[{"name":"Wayline-99.0.0-100-Intel.dmg"}]}"#.utf8)
            guard case .installable = ReleaseCheck.evaluate(local: version, status: 200, data: receipt, chip: "Intel") else {
                fatalError("official update not detected")
            }
        }
        let changed = try LocalInstall.identity(app)
        let settings = try Data(contentsOf: data.appending(path: "settings.json"))
        precondition(changed != id && settings == Data("example".utf8))
        try files.removeItem(at: binary)
        try files.removeItem(at: core)
        try files.removeItem(at: plist)
        try SetupRecord(root: data, installation: InstalledFile(path: app.path).installationID).requireReauthorization()
        let reinstall = Array(args.dropFirst()) + [changed]
        try LocalInstall.install(reinstall, app: app, support: root, library: service, serviceInstallation: { nil }) {
            installed, expected in
            let next = SetupRecord(root: data, installation: InstalledFile(path: installed.path).installationID)
            precondition(expected == nil && next.completed == nil && next.requiresReauthorization)
        }
        print("PASS isolated replacement, setup transfer, reauthorization, rollback, backup, service guard and upgrade comparison")
    }
}
