import Darwin
import Foundation
import Synchronization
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
    let processes = ConnectionProcesses(listeners: .init()) { _ in [:] }
    let first = processes.resolve(metadata(path: main), started: .now, mode: .always)
    let second = processes.resolve(metadata("Worker", path: helper), started: .now, mode: .strict)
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

@Test func socketLookupIsLazyScopedAndConservative() {
    let scans = Mutex(0)
    let peer = ConnectionProcesses.Peer(source: 48001, listener: 7890, udp: false)
    let match = ConnectionProcesses.Owner(pid: 123, path: "/usr/bin/curl", started: .distantPast)
    let processes = ConnectionProcesses(listeners: .init()) { _ in
        scans.withLock { $0 += 1 }
        return [peer: [match]]
    }
    func process(_ meta: MihomoController.Metadata, _ mode: KernelSettings.ProcessMode = .always) -> Connection.Process {
        processes.resolve(meta, started: .now, mode: mode)
    }
    #expect(process(metadata(type: "Inner")).isCore)
    #expect(process(metadata(), .off).evidence == .disabled)
    #expect(process(metadata(), .strict).evidence == .onDemand)
    #expect(process(metadata(listener: "9999")).evidence == .missing)
    #expect(scans.withLock { $0 } == 0)
    let cli = process(metadata())
    #expect(cli.name == "curl" && cli.pid == 123 && cli.app == nil && cli.evidence == .socket)
    #expect(process(metadata("curl", path: match.path)).evidence == .verified)
    #expect(process(metadata("other")).pid == nil)
    #expect(process(metadata(path: "/other/curl")).pid == nil)
    #expect(process(metadata(network: "udp")).pid == nil)
    #expect(process(metadata(source: "48002")).pid == nil)
    #expect(scans.withLock { $0 } == 1)
    let newer = ConnectionProcesses.Owner(pid: 456, path: "/usr/bin/curl", started: .distantFuture)
    for candidates in [[match, newer], [newer]] {
        let state = ConnectionProcesses(listeners: .init()) { _ in [peer: candidates] }
        #expect(state.resolve(metadata(), started: .now, mode: .always).name == nil)
    }
}

@Test func liveLoopbackSocketIdentifiesOnlyItsOwner() throws {
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    let size = socklen_t(MemoryLayout<sockaddr_in>.size)
    func openSocket() throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try #require(fd >= 0)
        return fd
    }
    func port(_ fd: Int32) throws -> UInt16 {
        var n = size
        let status = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) }
        }
        try #require(status == 0)
        return UInt16(bigEndian: address.sin_port)
    }
    let server = try openSocket()
    defer { close(server) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, size) }
    }
    try #require(bound == 0 && listen(server, 1) == 0)
    let listener = try port(server)
    let client = try openSocket()
    defer { close(client) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, size) }
    }
    try #require(connected == 0)
    let source = try port(client)
    var settings = ProxySettings()
    settings.mixedPort.port = Int(listener)
    let processes = ConnectionProcesses(listeners: settings)
    let row = processes.resolve(metadata(source: String(source), listener: String(listener)), started: .now, mode: .always)
    #expect(row.pid == Int(getpid()) && row.evidence == .socket)
    #expect(row.path != nil && row.name != nil)
}
