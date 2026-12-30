import Foundation
import Testing
@testable import WaylineBridgeMihomo
import WaylineApplication
import WaylinePersistence
import WaylineDomain
import Synchronization

@Test func tunNetworks() throws {
    let settings = TUNSettings()
    let value = try settings.validated(mtuText: "1280", included: "0.0.0.0/0\n::/0",
        excluded: " 10.0.0.0/8 \r\n\nfd00::/8\nFD00:0:0::/8\n192.0.2.1/32\n::1/128")
    #expect(value.routeAddress == ["0.0.0.0/0", "::/0"])
    #expect(value.routeExcludeAddress == ["10.0.0.0/8", "fd00::/8", "192.0.2.1/32", "::1/128"])
    for invalid in ["192.0.2.1/24", "10.0.0.0/33", "203.0.113.4", "::/129", "1::2/64", "a/b", "::/-1", "fe80::%en0/10"] {
        #expect(throws: TUNSettings.Issue.self) {
            try settings.validated(mtuText: "1500", included: invalid, excluded: "")
        }
    }
    #expect(throws: TUNSettings.Issue.self) {
        try settings.validated(mtuText: "1500", included: "FD00::/8", excluded: "fd00::/8")
    }
}

@Test @MainActor func tunRoundTrip() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"{"schemaVersion":1,"captureMode":"系统代理"}"#.utf8).write(to: root.appending(path: "settings.json"))
    let files = SettingsFiles(directory: root)
    let store = SettingsStore(repository: files)
    let editor = TUNEditor(store: store)
    #expect(editor.draft == TUNSettings())
    for invalid in ["", "abc", "1279", "65536"] {
        editor.mtu = invalid
        #expect(editor.issue != nil)
        editor.save()
        #expect(store.settings.tun == TUNSettings())
    }
    editor.mtu = "1400"
    editor.draft.device = "en0"
    #expect(editor.issue != nil)
    editor.draft.device = "utun8"
    editor.draft.stack = .mixed
    editor.draft.dnsHijack = .tcpAndUDP
    editor.draft.ipv6 = .disabled
    editor.draft.strictRoute = true
    editor.excluded = "192.168.0.0/16"
    store.update { $0.systemProxy.socks = false }
    editor.save()
    let reopened = try files.loadSettings()
    #expect(!editor.changed)
    #expect(reopened.tun == editor.draft)
    #expect(reopened.tun.mtu == 1400)
    #expect(!reopened.systemProxy.socks)
    #expect(reopened.captureMode == "系统代理")
    editor.load(TUNSettings())
    editor.save()
    #expect(try files.loadSettings().tun == TUNSettings())
}

@Test func tunStartupDiagnosticAcceptsOnlyFixedReasons() {
    for reason in [TUNStartupFailure.missingRoute, .defaultExit, .leaseCheck, .linkDown, .beforeFirst] {
        #expect(TUNStartupFailure.diagnostic(status: 503, body: Data(reason.rawValue.utf8)) == reason)
    }
    let body = Data("checkSecond".utf8)
    #expect(TUNStartupFailure.diagnostic(status: 503, body: body) == .checkSecond)
    #expect(TUNStartupFailure.diagnostic(status: 409, body: body) == .conflict)
    #expect(TUNStartupFailure.diagnostic(status: 500, body: body) == .controller)
    for data in [Data(), Data([255]), Data("stack login.example.org".utf8), Data("checkSecond\n".utf8)] {
        #expect(TUNStartupFailure.diagnostic(status: 503, body: data) == .controller)
    }
}

@Test func tunRouteDiagnosticsAreBoundedAndStageSpecific() throws {
    let row = try #require(TUNRouteDiagnostic(Data("checkFirst|rowMismatch|1|8|1|1|2049|2057".utf8)))
    #expect(row.stage == .checkFirst && row.reason == .rowMismatch && row.differences == 8)
    #expect(row.expectedFlags == 2049 && row.actualFlags == 2057)
    let set = try #require(TUNRouteDiagnostic(Data("checkSecond|earlyRoute|17|0|255|127|0|0|8".utf8)))
    #expect(set.errorDescription?.contains("[8/8]") == true)
    let write = try #require(TUNRouteDiagnostic(Data("addSecond||0|0|0|0|0|0|7".utf8)))
    #expect(write.errorDescription?.contains("[7/8]") == true)
    let selected = try #require(TUNRouteDiagnostic(Data("checkRoutes|upperLookup|16|0|0|0|0|0|0".utf8)))
    #expect(selected.errorDescription?.contains("#8") == true)
    #expect(TUNRouteDiagnostic(Data("checkSecond|earlyRoute|17|0|255|127|0|0|9".utf8)) == nil)
    #expect(TUNRouteDiagnostic(Data("checkRoutes|rowMismatch|18|1|1|0|2049|3|0".utf8)) == nil)
    for stage in ["beforeFirst", "checkFirst", "beforeSecond", "checkSecond", "beforeRaise", "raise", "checkRoutes"] {
        let detail = try #require(TUNRouteDiagnostic(Data((stage + "|leaseCheck|0|0|0|0|0|0").utf8)))
        #expect(detail.stage.rawValue == stage && detail.reason == .leaseCheck)
    }
    for code in ["unknown|rowMismatch|1|0|0|0|0|0", "checkFirst|login.example.org|1|0|0|0|0|0",
                 "checkFirst|earlyRoute|5|0|0|4|0|0", "checkSecond|linkDown|6|0|0|0|0|0",
                 "checkRoutes|rowMismatch|3|32|0|0|0|0", "checkRoutes|rowMismatch|3|0|0|0|0|4294967296"] {
        #expect(TUNRouteDiagnostic(Data(code.utf8)) == nil)
    }
}

@Test func tunProbeDiagnosticsRejectRawErrors() throws {
    for step in ["openDevice", "setupDevice", "addRoutes"] {
        let native = try #require(TUNProbeDiagnostic(Data(("stack:" + step + ":0:1").utf8)))
        #expect(native.stage == .stack && native.reason.rawValue == step)
        #expect(native.localizedDescription.contains("[errno 1]") && !native.localizedDescription.contains("UDP"))
    }
    for stage in ["direct", "nativeDNS", "source", "boundDNS", "dnsStart", "healthOpen", "health"] {
        let result = try #require(TUNProbeDiagnostic(Data((stage + ":descriptor:6:9").utf8)))
        #expect(result.stage.rawValue == stage && result.reason == .descriptor)
        #expect(result.localizedDescription.contains("[UDP6] [errno 9]"))
    }
    for invalid in ["direct:login.example.org:4:0", "unknown:unbound:6:0", "direct:unbound:5:0",
                    "direct:unbound:4:256", "health:send:4:0:extra", "direct::0:0",
                    "stack:addRoutes:4:1", "stack:unbound:0:1", "direct:addRoutes:0:1"] {
        #expect(TUNProbeDiagnostic(Data(invalid.utf8)) == nil)
    }
    let failure = Data(#"{"OK":false,"Port":0,"Count":0,"Hits":0,"Size":0,"TUNFailure":"dnsStart:otherInterface:4:0"}"#.utf8)
    let response = try JSONDecoder().decode(DNSResponse.self, from: failure)
    let code = try #require(response.tunFailure)
    let issue = try #require(TUNProbeDiagnostic(Data(code.utf8)))
    #expect(!response.ok && issue.stage == .dnsStart && issue.reason == .otherInterface)
}

// Drive the app side of the service protocol with pipes only. No executable,
// account files, privileged directories or real controller are used.
private final class ManagedPipes: Sendable {
    let reader, writer, output, lifetime, exitSignal: FileHandle
    let launches = Mutex(0)
    let stops = Mutex(0)

    init(version: String = CoreProcess.expectedVersion, country: CountrySnapshot? = nil, failure: String? = nil) throws {
        let input = Pipe(), reply = Pipe(), events = Pipe()
        reader = input.fileHandleForReading
        writer = input.fileHandleForWriting
        output = reply.fileHandleForReading
        lifetime = events.fileHandleForReading
        exitSignal = events.fileHandleForWriting
        var ready = ["event": "ready", "version": version]
        ready["countrySHA256"] = country?.hex
        if let failure { ready = ["event": "failed", "code": failure] }
        var frame = try JSONEncoder().encode(ready)
        frame.append(10)
        try reply.fileHandleForWriting.write(contentsOf: frame)
        try reply.fileHandleForWriting.close()
    }

    func process(in root: URL, country: CountrySnapshot? = nil) -> CoreProcess {
        CoreProcess(executable: root.appending(path: "absent"), expectedSHA256: Data(), lockDirectory: root) { [self] id, bytes in
            #expect(id == Child.linkID)
            #expect(bytes == country?.data ?? Data())
            launches.withLock { $0 += 1 }
            return (Int32.max, writer, output, lifetime, { [self] in
                stops.withLock { $0 += 1 }
                try? exitSignal.close()
            })
        }
    }
}

@Test func managedCoreKeepsTheDesktopLockUntilExit() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let yaml = Data("mode: rule\n".utf8)
    let country = CountrySnapshot(Data("fixture".utf8))
    let pipes = try ManagedPipes(country: country)
    let core = pipes.process(in: root, country: country)
    let api = try await core.start(yaml: yaml, country: country)
    #expect(api.managed && api.pid == Int32.max)
    #expect(api.socketPath == "/private/var/run/wl-" + Child.linkID.uuidString + "/core.sock")
    #expect(await core.isManaged)
    let second = try ManagedPipes()
    let rival = second.process(in: root)
    // Reject legacy daily grants before trying to reacquire the desktop lock.
    do {
        _ = try await rival.start(yaml: yaml, tunGrant: .init(id: UUID(), scope: .dailyTUN))
        Issue.record("a daily grant launched a second Core")
    } catch CoreProcessError.failed {}
    do {
        _ = try await rival.start(yaml: yaml)
        Issue.record("a second managed service was launched")
    } catch CoreProcessError.alreadyRunning {}
    #expect(second.launches.withLock { $0 } == 0)
    try pipes.exitSignal.close()
    await core.waitForExit()
    #expect(await !core.isRunning)
    #expect(pipes.stops.withLock { $0 } == 0)
    _ = try await rival.start(yaml: yaml)
    await rival.stop()
    await rival.stop()
    #expect(second.stops.withLock { $0 } == 1)
    #expect(try second.reader.readToEnd() == Data([0, 0, 0, UInt8(yaml.count)]) + yaml)
}

@Test func managedCoreRejectsMismatchAndReleasesTheLock() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let pipes = try ManagedPipes(version: "incompatible")
    let core = pipes.process(in: root)
    let yaml = Data("mode: rule\n".utf8)
    do {
        _ = try await core.start(yaml: yaml)
        Issue.record("unexpected version accepted")
    } catch CoreProcessError.failed {}
    #expect(pipes.stops.withLock { $0 } == 1)
    #expect(await !core.isManaged)
    let failed = try ManagedPipes(failure: "rule_provider:1:timeout")
    let loading = failed.process(in: root)
    do {
        _ = try await loading.start(yaml: yaml)
        Issue.record("failed rule provider accepted")
    } catch let failure as RuleLoadError {
        #expect(failure.group == 1 && failure.reason == "timeout")
    }
    #expect(failed.stops.withLock { $0 } == 1)
    #expect(await !loading.isManaged)
    let replacement = try ManagedPipes().process(in: root)
    _ = try await replacement.start(yaml: yaml)
    await replacement.stop()
}
