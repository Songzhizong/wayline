import Darwin
import Foundation
import WaylineDomain
import WaylineBridgeMihomo

extension ProcessTests {
    @MainActor static func concurrency(_ args: [String]) async throws {
        let limit = KernelSettings.SpeedTest.concurrencyRange.upperBound
        let mode = args[2]
        if mode.hasPrefix("dns") {
            let core = URL(fileURLWithPath: args[3]).standardizedFileURL
            let measurement = DNSMeasurement(liveRoutes: WaylineBridgeMihomo.DNSChannel.snapshot(),
                                             protectedCore: { core })
            var server = DNSServer("test", "Sample", "127.0.0.1:" + args[4])
            server.transport = "TCP"
            let ordered = mode == "dns-order"
            let partialCrash = mode == "dns-partial-crash"
            let ids = switch mode {
            case "dns-order": ["direct", "missing", "direct", "direct"]
            case "dns-partial-crash": ["direct", "direct", "direct", "queued"]
            default: Array(repeating: "direct", count: limit)
            }
            let task = Task {
                var replies = [String]()
                await measurement.run(ids, server: server, config: DNSSettings(), network: DNSNetwork(),
                                      concurrency: ordered || partialCrash ? 2 : limit) { id, row in
                    if mode == "dns-crash" || (partialCrash && !replies.isEmpty) {
                        precondition(row == nil)
                    } else {
                        precondition(row?.route == id)
                        if ordered && replies.count == 3 {
                            precondition(row?.status != "NOERROR" && (row?.ms ?? 0) >= 4500)
                        } else if id == "direct" {
                            precondition(row?.status == "NOERROR")
                        }
                    }
                    replies.append(id)
                    return true
                }
                return replies
            }
            if mode == "dns-cancel" {
                var lines = FileHandle.standardInput.bytes.lines.makeAsyncIterator()
                let signal = try await lines.next()
                precondition(signal == "cancel")
                task.cancel()
            }
            let replies = await task.value
            if mode == "dns-cancel" {
                precondition(replies.isEmpty)
            } else if partialCrash {
                precondition(replies == ["direct", "direct", "direct"], "Queued outlet received a result")
            } else if ordered {
                precondition(replies == ["missing", "direct", "direct", "direct"])
            } else {
                precondition(replies == ids)
            }
            return
        }

        // Only this test process inherits the constrained descriptor budget.
        var budget = rlimit(rlim_cur: 256, rlim_max: 1024)
        precondition(setrlimit(RLIMIT_NOFILE, &budget) == 0)
        let api = MihomoController(socketPath: args[3], pid: Int32(args[4])!)
        precondition(getrlimit(RLIMIT_NOFILE, &budget) == 0 && budget.rlim_cur > 256 && budget.rlim_max == 1024)
        let check = MihomoController.Check(address: "http://127.0.0.1:9/", method: "GET", proxy: "",
                                           timeout: 10, generation: 1, follow: false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<limit {
                group.addTask { _ = try await api.compare(check) }
                group.addTask { _ = try await api.check(check) }
            }
            // The fixture holds both full batches until these independent requests arrive.
            var lines = FileHandle.standardInput.bytes.lines.makeAsyncIterator()
            let signal = try await lines.next()
            precondition(signal == "ready")
            let routes = DNSRoutes(names: [:], version: "test")
            _ = try await api.tunDNS(UUID(), routes: routes, operation: .stats, after: 0)
            _ = try await api.check(check, measurement: true)
            try await group.waitForAll()
        }

        // Exhaust the isolated client after the successful batch. No request may
        // be attributed to the target when a local socket cannot be created.
        var descriptors = [Int32]()
        defer { for fd in descriptors { close(fd) } }
        while true {
            let fd = dup(STDIN_FILENO)
            if fd < 0 { break }
            descriptors.append(fd)
        }
        precondition(errno == EMFILE)
        do {
            _ = try await api.check(check)
            fatalError("unexpected service response")
        } catch ControllerError.descriptorLimit {}
    }
}
