import Foundation
import Synchronization
import WaylineDomain

/// Shared only by the lazy observations of one poll. RuntimeSession resolves new IDs once.
final class ConnectionProcesses: Sendable {
    private typealias App = (name: String, id: String?, path: String)
    private let applications = Mutex<[String: App]>([:])

    func resolve(_ meta: MihomoController.Metadata, mode: KernelSettings.ProcessMode) -> Connection.Process {
        if meta.type == "Inner" { return .init(isCore: true) }
        guard mode != .off else { return .init(evidence: .disabled) }
        let path = meta.processPath.isEmpty ? nil : meta.processPath
        let name = meta.process.isEmpty ? nil : meta.process
        if mode == .strict, path == nil, name == nil { return .init(evidence: .onDemand) }

        let process = name ?? path.map { URL(fileURLWithPath: $0).lastPathComponent }
        let app = path.flatMap { path -> App? in
            guard path.hasPrefix("/"), path.lowercased().contains(".app/") else { return nil }
            return applications.withLock { cache in
                if let cached = cache[path] { return cached }
                let app = Self.application(path)
                cache[path] = app
                return app
            }
        }
        return .init(app: app?.name, bundleID: app?.id, bundle: app?.path, name: process,
                     path: path, evidence: process == nil ? .missing : .kernel)
    }

    // Start at the outer app so nested Chromium and Electron helpers share its identity.
    private static func application(_ path: String) -> App? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let parts = url.pathComponents
        for index in parts.indices.dropLast() where parts[index].lowercased().hasSuffix(".app")
            && parts[index + 1] == "Contents" {
            let parent = URL(fileURLWithPath: NSString.path(withComponents: Array(parts[...index])), isDirectory: true)
            guard let bundle = Bundle(url: parent), let executable = bundle.executableURL,
                  FileManager.default.isExecutableFile(atPath: executable.path) else { continue }
            let name = ["CFBundleDisplayName", "CFBundleName"].lazy.compactMap {
                bundle.object(forInfoDictionaryKey: $0) as? String
            }.first { !$0.isEmpty }
            return (name ?? parent.deletingPathExtension().lastPathComponent, bundle.bundleIdentifier, parent.path)
        }
        return nil
    }
}
