import AppKit

/// Terminal-only installer. The caller has already closed the signing keychain.
#if !LOCAL_INSTALL_TEST
@main
#endif
@MainActor
enum LocalInstall {
    struct Failure: Error { let reason: String }
    static let files = FileManager.default

    static func identity(_ app: URL) throws -> String {
        var st = stat()
        guard lstat(app.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw Failure(reason: "安装路径不是普通应用目录。")
        }
        return "\(st.st_dev):\(st.st_ino)"
    }

    static func swap(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure(reason: "无法原子替换，请检查目录权限和磁盘空间。")
        }
    }

    static func backup(app: URL, data: URL, destination: URL, requirement: String) throws {
        let parent = destination.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let work = parent.appending(path: UUID().uuidString)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }
        try UpdateArchive.save(app: app, root: work, requirement: requirement)
        if files.fileExists(atPath: data.path) {
            _ = try identity(data)
            let zip = work.appending(path: "Previous-Data.zip")
            try UpdateArchive.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", data.path, zip.path])
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
            try UpdateArchive.run("/usr/bin/unzip", ["-tqq", zip.path])
        }
        if files.fileExists(atPath: destination.path) {
            _ = try identity(destination)
            try swap(work, destination)
        } else {
            try files.moveItem(at: work, to: destination)
        }
    }

    static func running(_ app: URL) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.bundleURL?.path == app.path }
    }

    static func quit(_ app: URL) throws {
        let instances = running(app)
        guard !instances.isEmpty else { return }
        print("正在正常退出旧版，请处理未保存的编辑。")
        guard instances.count == 1, instances[0].terminate() else {
            throw Failure(reason: "应用忙或存在多个进程，未替换。")
        }
        let end = Date().addingTimeInterval(90)
        while !running(app).isEmpty && Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        if !running(app).isEmpty { throw Failure(reason: "应用尚未退出，取消替换。") }
    }

    static func launch(_ app: URL, service: UUID?) throws {
        try UpdateArchive.run("/usr/bin/open", UpdateLaunch.arguments(for: app, service: service))
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            if running(app).contains(where: { $0.isFinishedLaunching }) { return }
        }
        throw Failure(reason: "无法确认新版启动，请检查应用状态。")
    }

    @discardableResult
    static func checkService(_ app: URL, binary: URL, plist: URL, leaf: String) throws -> Bool {
        let core = binary.deletingLastPathComponent().appending(path: "WaylineCore")
        guard [binary, core, plist].contains(where: { files.fileExists(atPath: $0.path) }) else { return false }
        func matches(_ installed: URL, id: String) -> Bool? {
            let bundled = app.appending(path: "Contents/Helpers/" + installed.lastPathComponent)
            let pin = "identifier \"\(id)\" and certificate leaf = H\"\(leaf)\""
            guard let expected = try? ServiceFiles.verifiedHashes(at: bundled, requirement: pin),
                  let actual = try? ServiceFiles.verifiedHashes(at: installed, requirement: pin) else { return nil }
            return actual == expected
        }
        let config = app.appending(path: "Contents/Resources/local.wayline.helper.plist")
        guard files.contentsEqual(atPath: config.path, andPath: plist.path),
              matches(binary, id: HelperIdentity.label) == true, files.fileExists(atPath: core.path) else {
            throw Failure(reason: """
            需要更换系统服务，已停止安装。首次升级到支持独立更新内核的 Helper 需要重新授权。
            请在原应用中选择「设置 → 高级 → 系统服务 → 更多（…）→ 为手动升级移除服务…」。
            较早版本请在「设置 → 高级 → 应用管理」中选择「准备更新…」。
            等待应用退出后，安装已生成的本地 DMG，再按提示重新授权。
            """)
        }
        guard let sameCore = matches(core, id: HelperIdentity.coreID) else {
            throw Failure(reason: "内核签名或标识校验失败，已停止安装。请核对原服务和安装包。")
        }
        return !sameCore
    }

    static func install(_ args: [String], app: URL, support: URL, library: URL,
                        serviceInstallation: () throws -> UUID?, start: (URL, UUID?) throws -> Void) throws {
        guard args.count == 7 else { throw Failure(reason: "请使用 ./Scripts/local-dmg.sh --install。") }
        let disk = URL(fileURLWithPath: args[0])
        let arch = args[1], leaf = args[2], version = args[3], build = args[4], stamp = args[5], original = args[6]
        guard leaf.range(of: "^[A-F0-9]{40}$", options: .regularExpression) != nil else { throw Failure(reason: "无效签名身份。") }
        let data = support.appending(path: "Wayline")
        let saved = support.appending(path: "WaylineBuild/LocalBackup")
        let requirement = "identifier \"local.wayline.app\" and certificate leaf = H\"\(leaf)\""
        let stage = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        var cleanup = true
        defer { if cleanup { try? files.removeItem(at: stage) } }
        let chip = arch == "arm64" ? "Apple-Silicon" : "Intel"
        // The transport filename carries a local stamp. Check the original version/build independently.
        let candidate = try UpdateImage.extract(diskImage: disk, tag: "v" + version,
            image: "Wayline-\(version)-\(build)-\(chip).dmg", directory: stage,
            appRequirement: requirement, imageRequirement: "identifier \"local.wayline.image\" and certificate leaf = H\"\(leaf)\"")
        guard Bundle(url: candidate)?.object(forInfoDictionaryKey: "WaylineLocalBuild") as? String == stamp else {
            throw Failure(reason: "安装包与本次本地构建不符。")
        }
        let verify = URL(fileURLWithPath: "Scripts/verify-release.sh").path
        try UpdateArchive.run(verify, [candidate.path, leaf, arch])
        try UpdateArchive.run(verify, [app.path, leaf, arch])
        func checkCurrent() throws -> Bool {
            guard try identity(app) == original else { throw Failure(reason: "构建期间原应用已更换，停止安装。") }
            return try checkService(candidate, binary: library.appending(path: "Wayline/WaylineHelper"),
                                    plist: library.appending(path: "LaunchDaemons/local.wayline.helper.plist"), leaf: leaf)
        }
        let updateCore = try checkCurrent()
        let service = try serviceInstallation()
        var sync: UpdateLaunch.CoreSync?
        if updateCore {
            guard let service else { throw Failure(reason: "系统服务已变更，停止替换。") }
            sync = .init(installation: service, appRequirement: requirement)
        }
        let wasRunning = !running(app).isEmpty
        try quit(app)
        let setup = SetupRecord(root: data, installation: InstalledFile(path: app.path).installationID)
        do {
            print("正在备份旧应用和正式数据…")
            try backup(app: app, data: data, destination: saved, requirement: requirement)
            guard try checkCurrent() == updateCore, try serviceInstallation() == service else { throw Failure(reason: "系统服务已变更，停止替换。") }
            guard running(app).isEmpty else { throw Failure(reason: "检测到应用重新启动，停止替换。") }
            try swap(candidate, app)
        } catch {
            if wasRunning, running(app).isEmpty, (try? identity(app)) == original { try? start(app, nil) }
            throw error
        }
        var transferred: SetupMode?
        do {
            if let sync {
                print("正在通过已授权的系统服务更新内核…")
                try sync.run(in: app)
            }
            let next = InstalledFile(path: app.path).installationID
            transferred = try setup.transfer(to: next, reusingService: service != nil)
            try start(app, service)
        } catch {
            guard running(app).isEmpty else { throw error }
            cleanup = false
            try swap(candidate, app)
            cleanup = true
            if let transferred { try setup.finish(transferred) }
            do { try sync?.run(in: app) }
            catch { throw Failure(reason: "已还原原应用，但未能确认系统内核已恢复。请在原应用中检查系统服务。") }
            if wasRunning { try? start(app, nil) }
            throw Failure(reason: "新版未启动，已还原原应用。数据备份保留在 WaylineBuild/LocalBackup。")
        }
        print("已启动 Wayline \(version) (\(build)) · 本地构建 \(stamp)。备份位于 ~/Library/Application Support/WaylineBuild/LocalBackup。")
    }

    static func main() {
        do {
            try install(Array(CommandLine.arguments.dropFirst()), app: URL(fileURLWithPath: "/Applications/Wayline.app"),
                        support: URL.applicationSupportDirectory, library: URL(fileURLWithPath: "/Library"),
                        serviceInstallation: {
                            if ServiceFiles.absent { return nil }
                            guard let id = ServiceFiles.installation(owner: getuid()),
                                  (try? ServiceFiles.requireInstalledCore()) != nil else {
                                throw Failure(reason: "系统服务文件或归属异常，请在原版中核实安装和恢复状态。")
                            }
                            return id
                        }, start: launch)
        }
        catch {
            print((error as? Failure)?.reason ?? "本地安装失败，请检查签名、备份空间和写入权限。")
            exit(1)
        }
    }
}
