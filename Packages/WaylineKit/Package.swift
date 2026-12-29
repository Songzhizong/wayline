// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WaylineKit",
    platforms: [.macOS(.v15)],
    products: ["WaylineSystemProxy", "WaylineDomain", "WaylineApplication", "WaylinePersistence", "WaylineMock", "WaylineRuntimeAPI", "WaylineCoreSPI", "WaylineBridgeMihomo", "WaylineRuntime"]
        .map { .library(name: $0, targets: [$0]) } + [
            .library(name: "WaylineStandalone", type: .static, targets: ["WaylineSystemProxy", "WaylinePersistence", "WaylineMock", "WaylineRuntimeAPI", "WaylineCoreSPI", "WaylineBridgeMihomo", "WaylineRuntime"])
        ],
    dependencies: [.package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.1")],
    targets: [
        .target(name: "WaylineNetworkValues"),
        .target(name: "WaylineDomain", dependencies: ["WaylineNetworkValues"]),
        .target(name: "WaylineProxyService", dependencies: ["WaylineNetworkValues"]),
        .target(name: "WaylineSystemProxy", dependencies: ["WaylineDomain", "WaylineProxyService"]),
        .executableTarget(name: "WaylineHelper", dependencies: ["WaylineProxyService", "CWaylineTUN"]),
        .target(name: "CWaylineTUN", linkerSettings: [.linkedLibrary("bsm"), .linkedFramework("Security")]),
        .target(name: "CWaylineHTTP", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "WaylineRuntime", dependencies: ["WaylineDomain", "WaylineApplication", "WaylineRuntimeAPI", "WaylineCoreSPI"]),
        .target(name: "WaylineBridgeMihomo", dependencies: [
            "WaylineDomain", "WaylineApplication", "WaylineRuntimeAPI", "WaylineCoreSPI", "CWaylineHTTP", "Yams"
        ]),
        .target(name: "WaylineApplication", dependencies: ["WaylineDomain"]),
        .target(name: "WaylinePersistence", dependencies: ["WaylineDomain", "WaylineApplication", "WaylineRuntimeAPI", "Yams"]),
        .target(name: "WaylineRuntimeAPI", dependencies: ["WaylineDomain", "WaylineApplication"]),
        .target(name: "WaylineCoreSPI", dependencies: ["WaylineDomain", "WaylineApplication", "WaylineRuntimeAPI"]),
        .target(name: "WaylineMock", dependencies: ["WaylineRuntimeAPI", "WaylineCoreSPI", "WaylineApplication", "WaylineDomain"]),
        .testTarget(name: "WaylineKitTests", dependencies: ["WaylineProxyService",
            "WaylineSystemProxy", "WaylineDomain", "WaylineApplication", "WaylinePersistence", "WaylineMock", "WaylineRuntimeAPI", "WaylineCoreSPI", "WaylineBridgeMihomo", "WaylineRuntime", "Yams"
        ])
    ]
)
