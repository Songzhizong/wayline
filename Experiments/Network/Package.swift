// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "NetworkLab", platforms: [.macOS(.v15)],
  products: [.executable(name: "network-lab", targets: ["NetworkLab"])],
  targets: [
    .target(name: "CRoutes"),
    .executableTarget(name: "NetworkLab", dependencies: ["CRoutes"]),
    .testTarget(name: "LabTests", dependencies: ["NetworkLab"]),
  ])
