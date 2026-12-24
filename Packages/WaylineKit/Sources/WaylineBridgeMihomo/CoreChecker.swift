import CryptoKit
import Darwin
import Foundation
import WaylineRuntimeAPI

/// Only the compiled candidate crosses the process boundary. No source documents,
/// subscription URLs or resource maps are passed alongside it.
struct CoreChecker: Sendable {
    private let executable: URL
    private let expectedSHA256: Data

    /// The build or trusted bundle supplies the pinned digest, never the configuration.
    init(executable: URL, expectedSHA256: Data) {
        self.executable = executable
        self.expectedSHA256 = expectedSHA256
    }

    struct Report: Decodable, Sendable {
        struct Issue: Decodable, Sendable {
            let code: String
            let section: String?
            let group: Int?
            let index: Int?
        }
        let schemaVersion: Int
        let mihomoVersion: String
        let valid: Bool
        let diagnostics: [Issue]
        let countries: [String]?
    }

    func check(_ candidate: MihomoCompilation) async throws -> Report {
        try await check(candidate, timeout: .seconds(15))
    }

    func check(_ candidate: MihomoCompilation, timeout: Duration) async throws -> Report {
        try Task.checkCancellation()
        return try await check(yaml: candidate.yaml, country: candidate.country, timeout: timeout)
    }

    func validateCountry(_ data: Data) async throws {
        let probe = Data("mode: rule\nrules: ['GEOIP,CN,REJECT', 'MATCH,DIRECT']".utf8)
        guard try await check(yaml: probe, country: CountrySnapshot(data), timeout: .seconds(15)).valid else {
            throw CompilationDiagnostic("invalid_country", String(localized: "GeoIP 数据库未通过离线校验。", table: "Runtime"))
        }
    }

    func countries(_ addresses: [String], data: Data) async throws -> [String] {
        let report = try await check(yaml: JSONEncoder().encode(addresses), country: CountrySnapshot(data),
                                     timeout: .seconds(15), command: "countries")
        guard report.valid, let codes = report.countries, codes.count == addresses.count else {
            throw CompilationDiagnostic("invalid_country", String(localized: "无法查询地区。", table: "Runtime"))
        }
        return codes
    }

    private func check(yaml: Data, country: CountrySnapshot?, timeout: Duration, command: String = "check") async throws -> Report {
        let failure = CompilationDiagnostic("check_failed", String(localized: "无法完成隔离的内核检查。", table: "Runtime"))
        let manager = FileManager.default
        let work = manager.temporaryDirectory.appendingPathComponent("WaylineCheck-" + UUID().uuidString)
        do {
            try manager.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { throw failure }
        defer { try? manager.removeItem(at: work) }
        // Verify and run a private snapshot. A concurrent rebuild can replace the
        // original between the digest check and exec. Reject copied symlinks.
        let core = work.appendingPathComponent("WaylineCore")
        let untrusted = CompilationDiagnostic("untrusted_core", String(localized: "找不到已验证的 WaylineCore。", table: "Runtime"))
        guard executable.isFileURL, expectedSHA256.count == SHA256.byteCount,
              (try? manager.attributesOfItem(atPath: executable.path)[.type] as? FileAttributeType) == .typeRegular else {
            throw untrusted
        }
        do { try manager.copyItem(at: executable, to: core) } catch { throw untrusted }
        guard (try? manager.attributesOfItem(atPath: core.path)[.type] as? FileAttributeType) == .typeRegular,
              manager.isExecutableFile(atPath: core.path),
              let binary = try? Data(contentsOf: core, options: .mappedIfSafe),
              Data(SHA256.hash(data: binary)) == expectedSHA256 else { throw untrusted }
        try Task.checkCancellation()
        let process = Process()
        // Fail closed on systems without this extra network isolation layer.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        // Foundation shortens /private/var to /var. Sandbox subpaths use
        // the physical path, including for the parser's temporary directory.
        guard let canonical = realpath(work.path, nil) else { throw failure }
        defer { free(canonical) }
        let policy = """
        (version 1)(allow default)(deny network*)(deny file-write*)
        (deny file-read* (subpath (param "USERHOME")))
        (allow file-read* file-write* (subpath (param "WORK")) (literal "/dev/null"))
        """
        process.arguments = ["-D", "WORK=" + String(cString: canonical), "-D", "USERHOME=" + manager.homeDirectoryForCurrentUser.path,
                             "-p", policy, core.path, command]
        process.currentDirectoryURL = work
        process.environment = ["HOME": work.path, "TMPDIR": work.path, "PATH": "/usr/bin:/bin"]
        try country?.stage(work, for: process)
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        let fd = writer.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw failure }
        do { try process.run() } catch { throw failure }
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            try? writer.close()
            try? reader.close()
        }

        // Keep both directions bounded even if a child exits before reading stdin.
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var offset = 0, response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw CompilationDiagnostic("check_timeout", String(localized: "内核配置检查超时。", table: "Runtime"))
            }
            var progressed = false
            if offset < yaml.count {
                let written = yaml.withUnsafeBytes { bytes in
                    Darwin.write(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                }
                if written > 0 {
                    progressed = true
                    offset += written
                    if offset == yaml.count { try? writer.close() }
                } else if written < 0 && errno != EAGAIN && errno != EINTR { throw failure }
            }
            let count = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                response.append(contentsOf: buffer.prefix(count))
                guard response.count <= 64 * 1024 else { throw failure }
                progressed = true
            } else if count == 0 && !process.isRunning { break }
            else if count < 0 && errno != EAGAIN && errno != EINTR { throw failure }
            if !progressed { try await Task.sleep(for: .milliseconds(3)) }
        }
        guard offset == yaml.count, process.terminationReason == .exit,
              let report = try? JSONDecoder().decode(Report.self, from: response),
              report.schemaVersion == 1, report.mihomoVersion == CoreProcess.expectedVersion,
              report.valid == report.diagnostics.isEmpty,
              process.terminationStatus == (report.valid ? 0 : 1) else { throw failure }
        return report
    }
}
