import Foundation

struct AppPaths {
    let root: URL
    let legacyService: String
    var data: URL { root.appending(path: "Data") }
    var subscriptions: URL { root.appending(path: "Subscriptions") }

    static var current: Self {
        #if DEBUG
        let configured = Bundle.main.object(forInfoDictionaryKey: "WaylineDevelopmentRoot") as? String
        let project = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let root = configured.map { URL(filePath: $0) } ?? project.appending(path: "Local")
        return Self(root: root, legacyService: "local.wayline.subscriptions.debug")
        #else
        return Self(root: URL.applicationSupportDirectory.appending(path: "Wayline"),
                    legacyService: "local.wayline.subscriptions")
        #endif
    }
}
