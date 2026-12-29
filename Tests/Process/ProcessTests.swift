import CryptoKit
import Darwin
import Foundation

@main
struct ProcessTests {
    static func main() async throws {
        let args = CommandLine.arguments
        if args[1] == "--concurrency" { return try await concurrency(args) }
        let root = URL(fileURLWithPath: args[1])
        let core = URL(fileURLWithPath: args[2]).standardizedFileURL
        let port = Int(args[3])!
        let target = Int(args[5])!
        let socket = root.appendingPathComponent("mock.sock").path
        let mock = MihomoController(socketPath: socket, pid: Int32(args[4])!)
        do {
            _ = try await MihomoController(socketPath: socket, pid: getpid()).version()
            fatalError("accepted a different peer")
        } catch ControllerError.unavailable {}
        let mockVersion = try await mock.version()
        precondition(mockVersion == "uds")
        let request = Task { try await mock.version() }
        try await Task.sleep(for: .milliseconds(100))
        request.cancel()
        do { _ = try await request.value; fatalError("missing cancellation") } catch is CancellationError {}
        print("UDS peer, chunked response, cancellation passed")

        let data = try Data(contentsOf: core, options: .mappedIfSafe)
        let digest = Data(SHA256.hash(data: data))
        let process = CoreProcess(executable: core, expectedSHA256: digest, lockDirectory: root)
        let yaml = Data("""
        mode: rule
        port: \(port)
        allow-lan: false
        bind-address: 127.0.0.1
        unified-delay: false
        proxy-groups:
          - { name: wl_group, type: select, proxies: [REJECT, DIRECT], default-selected: REJECT, empty-fallback: REJECT }
        rules: [ "AND,((IP-CIDR,127.0.0.1/32,no-resolve),(DST-PORT,\(target))),wl_group", "MATCH,REJECT" ]
        """.utf8)
        let wrong = CoreProcess(executable: core, expectedSHA256: Data(repeating: 0, count: 32))
        do { _ = try await wrong.start(yaml: yaml); fatalError("digest ignored") }
        catch CoreProcessError.untrustedCore {}
        do { _ = try await process.start(yaml: yaml, timeout: .zero); fatalError("deadline ignored") }
        catch CoreProcessError.timeout {}
        do { _ = try await process.start(yaml: Data("bad".utf8)); fatalError("invalid YAML accepted") }
        catch CoreProcessError.failed {}
        print("digest, signature, timeout and failure cleanup passed")

        let other = CoreProcess(executable: core, expectedSHA256: digest, lockDirectory: root)
        for i in 0..<3 {
            let api = try await process.start(yaml: yaml)
            do { _ = try await process.start(yaml: yaml); fatalError("duplicate process") }
            catch CoreProcessError.alreadyRunning {}
            do { _ = try await other.start(yaml: yaml); fatalError("duplicate owner") }
            catch CoreProcessError.alreadyRunning {}
            let version = try await api.version()
            let config = try await api.configs()
            let rules = try await api.rules()
            let snapshot = try await api.connections()
            let proxies = try await api.proxies()
            precondition(version == CoreProcess.expectedVersion && config.port == port && config.generation == 1)
            precondition(rules.last?.proxy == "REJECT" && snapshot.connections.isEmpty && !proxies.isEmpty)
            if i == 1 { try await testConnections(api, port: port, target: target) }
            try await api.reload(yaml: yaml)
            let reloaded = try await api.configs()
            precondition(reloaded.generation == (i == 1 ? 4 : 2))
            do { try await api.reload(yaml: Data("bad".utf8)); fatalError("invalid reload accepted") }
            catch ControllerError.rejected {}
            if i == 0 {
                precondition(kill(api.pid, SIGKILL) == 0)
                await process.waitForExit()
            } else {
                await process.stop()
            }
            let running = await process.isRunning
            precondition(!running && !FileManager.default.fileExists(atPath: api.socketPath))
        }
        print("signed launch, exclusive ownership, controller, reload, crash, stop, restart passed")
    }

    static func testConnections(_ api: MihomoController, port: Int, target: Int) async throws {
        let before = try await api.proxies()
        precondition(before["wl_group"]?.now == "REJECT")
        try await api.select(group: "wl_group", member: "DIRECT")
        let after = try await api.proxies()
        precondition(after["wl_group"]?.now == "DIRECT")
        let url = URL(string: "http://127.0.0.1:\(target)/delay")!
        let generation = try await api.configs().generation
        let ms = try await api.delay(name: "DIRECT", url: url, generation: generation)
        precondition(ms > 0)

        let slow = URL(string: "http://127.0.0.1:\(target)/slow")!
        let batch = (0..<12).map { _ in Task { try await api.delay(name: "DIRECT", url: slow, generation: generation) } }
        try await Task.sleep(for: .milliseconds(250))
        let started = ContinuousClock.now
        _ = try await api.connections()
        try await api.select(group: "wl_group", member: "DIRECT")
        precondition(started.duration(to: .now) < .seconds(1))
        for task in batch { task.cancel() }
        for task in batch { _ = await task.result }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        precondition(fd >= 0)
        defer { close(fd) }
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        precondition(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout.size(ofValue: tv))) == 0)
        precondition(fcntl(fd, F_SETNOSIGPIPE, 1) == 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout.size(ofValue: address))
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t($0.pointee.sa_len)) }
        }
        precondition(connected == 0)
        let destination = "127.0.0.1:\(target)"
        let request = Data("CONNECT \(destination) HTTP/1.1\r\nHost: \(destination)\r\n\r\nwayline-test\n".utf8)
        let count = request.withUnsafeBytes { write(fd, $0.baseAddress, request.count) }
        precondition(count == request.count)
        var response = Data(), buffer = [UInt8](repeating: 0, count: 2048)
        while response.count < 4096 && !response.suffix(10).elementsEqual("direct-ok\n".utf8) {
            let n = read(fd, &buffer, buffer.count)
            precondition(n > 0)
            response.append(contentsOf: buffer.prefix(n))
        }
        precondition(response.suffix(10).elementsEqual("direct-ok\n".utf8))
        let snapshot = try await api.connections()
        guard let row = snapshot.connections.first(where: { $0.metadata.destinationPort == String(target) })
        else { fatalError("missing TCP connection") }
        precondition(row.metadata.destinationIP == "127.0.0.1" && row.chains?.contains("DIRECT") == true)
        try await api.close(id: row.id)
        precondition(read(fd, &buffer, buffer.count) == 0)
        let closed = try await api.connections()
        precondition(!closed.connections.contains { $0.id == row.id })
        print("selector, local HEAD delay, CONNECT echo, connection metadata and close passed")
    }
}
