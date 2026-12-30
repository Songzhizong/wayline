import Foundation
import Testing
@testable import WaylineBridgeMihomo
import WaylineDomain
import WaylineApplication

private func metadata(_ name: String = "", path: String = "", source: String = "48001", listener: String = "7890",
                      network: String = "tcp", type: String = "HTTPS") -> MihomoController.Metadata {
    .init(network: network, type: type, sourceIP: "127.0.0.1", destinationIP: "", sourcePort: source,
          destinationPort: "443", inboundPort: listener, inboundName: "", host: "example.invalid",
          process: name, processPath: path, sniffHost: "")
}

@Test func connectionHelperAndMainProcessShareTheInstalledApp() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
    defer { try? files.removeItem(at: root) }
    func executable(_ folder: URL, _ name: String) throws -> String {
        let contents = folder.appending(path: "Contents")
        let file = contents.appending(path: "MacOS/" + name)
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.fixture." + name, "CFBundleDisplayName": name + " App",
                    "CFBundleExecutable": name, "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        try Data().write(to: file)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file.path
    }
    let app = root.appending(path: "Example.app")
    let main = try executable(app, "Editor")
    let helper = try executable(app.appending(path: "Contents/Frameworks/Worker.app"), "Worker")
    let processes = ConnectionProcesses()
    let first = processes.resolve(metadata(path: main), mode: .always)
    let second = processes.resolve(metadata("Worker", path: helper), mode: .strict)
    #expect(first.name == "Editor" && first.app == "Editor App" && first.bundle == app.path)
    #expect(second.app == first.app && second.key == first.key && second.bundleID == "test.fixture.Editor")
    #expect(second.name == "Worker" && second.path == helper && second.pid == nil && second.evidence == .kernel)
    let row = Connection(session: .now, started: .now, process: second, host: nil, ip: nil, port: 443,
        transport: "TCP", inbound: "HTTPS", capture: "", domainSource: nil, origin: .unknown, rule: "",
        exit: .direct, revision: UUID(), profile: "")
    var filter = ConnectionFilter()
    filter.identified = true
    for term in ["Editor App", "test.fixture.Editor", "Worker"] {
        filter.query = term
        #expect(filter.matches(row))
    }
}

@Test func connectionUsesOnlyNativeProcessEvidence() {
    let processes = ConnectionProcesses()
    #expect(processes.resolve(metadata(type: "Inner"), mode: .off).isCore)
    #expect(processes.resolve(metadata(), mode: .off).evidence == .disabled)
    #expect(processes.resolve(metadata(), mode: .strict).evidence == .onDemand)
    #expect(processes.resolve(metadata(), mode: .always).evidence == .missing)
    let cli = processes.resolve(metadata("curl"), mode: .always)
    #expect(cli.name == "curl" && cli.pid == nil && cli.app == nil && cli.evidence == .kernel)
}
