import CWaylineTUN
import Foundation
import WaylineProxyService

// Serialize admission with proxy/DNS publication and maintenance. The
// privileged worker has a fixed path, an authenticated app parent, and
// a private control pipe. No paths, routes or descriptor IDs cross XPC.
final class TUNSupervisor: @unchecked Sendable {
    private let gate = NSLock()
    private let owner: uid_t
    private let core: String
    private var active: (id: UUID, pid: pid_t, worker: Process, control: FileHandle)?
    private var pending = false
    private var drainedUntil: ContinuousClock.Instant?

    init(owner: uid_t, core: String) {
        self.owner = owner
        self.core = core
        pending = wayline_tun_recover_daily(core) != 0
    }

    private func recover() -> Int {
        if pending { pending = wayline_tun_recover_daily(core) != 0 }
        return pending ? HelperFailure.tunRecovery.rawValue : 0
    }

    private func reap() {
        guard let current = active, !current.worker.isRunning else { return }
        try? current.control.close()
        active = nil
        pending = true
        _ = recover()
    }

    func tick() { gate.withLock { reap() } }

    func whenIdle(proxyOwner: pid_t? = nil, drain: Bool = false, _ body: () -> Int) -> Int {
        gate.withLock {
            reap()
            guard active == nil || active?.pid == proxyOwner else { return HelperFailure.busy.rawValue }
            let result = recover()
            guard result == 0 else { return result }
            let code = body()
            if drain && code == 0 { drainedUntil = .now + .seconds(60) }
            return code
        }
    }

    func terminate() {
        gate.withLock {
            drainedUntil = .now + .seconds(60)
            stop()
        }
    }

    private func stop() {
        guard let current = active else { return }
        try? current.control.close()
        // Allow the normal recovery window, but never hold the admission
        // lock indefinitely if a worker stalls during teardown.
        let worker = current.worker
        let timeout = DispatchWorkItem { if worker.isRunning { worker.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 22, execute: timeout)
        defer { timeout.cancel() }
        worker.waitUntilExit()
        reap()
    }

    func request(_ id: UUID, pid: pid_t, operation: TUNOperation, available: () -> Bool) -> Int {
        gate.withLock {
            reap()
            if let current = active {
                guard current.id == id, current.pid == pid else { return HelperFailure.busy.rawValue }
                switch operation {
                case .start: return HelperFailure.busy.rawValue
                case .renew:
                    var beat: UInt8 = 72
                    guard write(current.control.fileDescriptor, &beat, 1) == 1 else { return HelperFailure.expired.rawValue }
                    return 0
                case .stop:
                    stop()
                    return pending ? HelperFailure.tunRecovery.rawValue : 0
                }
            }
            if operation == .stop { return recover() }
            guard operation == .start else { return HelperFailure.expired.rawValue }
            guard !pending else { return HelperFailure.tunRecovery.rawValue }
            guard drainedUntil.map({ .now >= $0 }) ?? true, available() else { return HelperFailure.busy.rawValue }
            guard wayline_tun_available(pid) else { return HelperFailure.tunConflict.rawValue }
            let worker = Process(), input = Pipe(), output = Pipe()
            worker.executableURL = URL(fileURLWithPath: HelperIdentity.executable)
            worker.arguments = ["--daily-worker", id.uuidString, String(owner), String(pid)]
            worker.environment = [:]
            worker.standardInput = input
            worker.standardOutput = output
            let control = input.fileHandleForWriting
            guard fcntl(control.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
                  fcntl(control.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { return HelperFailure.service.rawValue }
            do { try worker.run() } catch { return HelperFailure.service.rawValue }
            active = (id, pid, worker, control)
            var ready = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var byte: UInt8 = 0
            guard poll(&ready, 1, 3000) == 1, read(ready.fd, &byte, 1) == 1, byte == 82 else {
                stop()
                return HelperFailure.unavailable.rawValue
            }
            return 0
        }
    }
}
