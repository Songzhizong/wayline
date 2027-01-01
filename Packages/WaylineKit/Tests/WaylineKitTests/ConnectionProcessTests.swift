import Foundation
import Network
import Testing
@testable import WaylineBridgeMihomo
import WaylineDomain
import WaylineApplication

private func metadata(_ name: String = "", path: String = "", source: String = "48001", listener: String = "7890",
                      network: String = "tcp", type: String = "HTTPS", ip: String? = "127.0.0.1") -> MihomoController.Metadata {
    .init(network: network, type: type, sourceIP: ip, destinationIP: "", sourcePort: source,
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

@Test func connectionSourceUsesExactInterfaceAddressesAndNativeListeners() throws {
    let v4 = try #require(IPv4Address("192.0.2.10"))
    let v6 = try #require(IPv6Address("2001:db8::10"))
    let local = Set([v4.rawValue, v6.rawValue])
    var listeners = ProxySettings()
    listeners.allowLan = true
    listeners.httpPort.enabled = true
    listeners.socksPort.enabled = true
    func source(_ ip: String?, _ type: String = "HTTPS", _ port: String = "7890", _ network: String = "tcp") -> Connection.Source {
        ConnectionSources.resolve(metadata(listener: port, network: network, type: type, ip: ip),
                                  listeners: listeners, local: local)
    }
    for ip in ["127.0.0.1", "127.0.0.2", "::1", "192.0.2.10", "::ffff:192.0.2.10", "2001:0db8::10"] {
        #expect(source(ip).kind == .local)
    }
    let peer = "192.0.2.20"
    let mapped = source("::ffff:192.0.2.20")
    #expect(mapped.kind == .lan && mapped.ip == peer && mapped.port == 48001 && mapped.inboundPort == 7890)
    #expect(source("2001:db8::20", "HTTP", "7891").kind == .lan)
    #expect(source(peer, "Socks4", "7892").kind == .lan)
    #expect(source(peer, "Socks5", "7892").kind == .lan)
    #expect(source(peer, "Socks5", "7890", "udp").kind == .lan)
    #expect(source(peer, "Socks5", "7891").kind == .unknown)
    #expect(source(peer, "HTTPS", "7892").kind == .unknown)
    #expect(source(peer, "HTTP", "0").kind == .unknown)
    #expect(source("10.0.0.2", "Tun").kind == .unknown)
    #expect(source(peer, "Inner").kind == .core)
    for ip in [nil, "", "invalid", "0.0.0.0", "::", "ff02::1"] {
        #expect(source(ip).kind == .unknown)
    }
    #expect(ConnectionSources.resolve(metadata(ip: peer), listeners: listeners, local: []).kind == .unknown)
    listeners.httpPort.enabled = false
    #expect(source(peer, "HTTP", "7891").kind == .unknown)
    listeners.credentialID = UUID()
    #expect(source(peer, "Socks5", "7892", "udp").kind == .unknown)
    #expect(source(peer, "Socks5", "7890").kind == .lan)
    listeners.allowLan = false
    #expect(source(peer).kind == .unknown)
}
