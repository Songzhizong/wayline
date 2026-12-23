// swift-tools-version: 6.0
import PackageDescription

// build-debug-app.py stages this manifest beside a stable snapshot of the app.
let package = Package(
    name: "WaylineDebugApp",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../Packages/WaylineKit")],
    targets: [
        .executableTarget(
            name: "Wayline",
            dependencies: [.product(name: "WaylineStandalone", package: "WaylineKit")],
            path: "Wayline",
            swiftSettings: [.define("COMMAND_LINE_BUILD")]
        )
    ]
)
