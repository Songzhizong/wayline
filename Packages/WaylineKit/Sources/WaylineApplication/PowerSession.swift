import Foundation
import Observation
import WaylineDomain

@MainActor @Observable
public final class PowerSession {
    public enum Phase: Equatable, Sendable {
        case stopped, starting(Int), running, localOnly, failed
    }

    @ObservationIgnored public var phaseChanged: ((Phase) -> Void)?
    public private(set) var phase: Phase {
        didSet { phaseChanged?(phase) }
    }
    public private(set) var started: Date?
    private var startingTarget: (phase: Phase, tun: Bool)?
    public var startingTUN: Bool { !usingTUN && (startingTarget?.tun == true || operation == .adding(.tun)) }
    public private(set) var failedLocalStart = false
    public var retainingLocal: Bool { phase == .localOnly || startingTarget?.phase == .localOnly }
    private let start: @Sendable () async throws -> Void
    private let step: Duration
    @ObservationIgnored private var pending: Task<Void, Never>?

    public init(started: Date? = nil, step: Duration = .milliseconds(220),
                start: @escaping @Sendable () async throws -> Void) {
        self.started = started
        desiredCapture = started == nil ? [] : [.system]
        phase = started == nil ? .stopped : .running
        self.step = step
        self.start = start
    }

    // The preview path retains its deterministic startup sequence.
    public private(set) var localRuntime = false
    public private(set) var stopping = false
    @ObservationIgnored private var launch: (@MainActor () async throws -> Void)?
    @ObservationIgnored private var shutdown: (@MainActor () async -> Void)?
    @ObservationIgnored public var restartLocal: (() -> Void)?

    public func connectLocal(start: @escaping @MainActor () async throws -> Void,
                             stop: @escaping @MainActor () async -> Void) {
        localRuntime = true
        launch = start
        shutdown = stop
    }

    @ObservationIgnored public var acquire: (@MainActor () async throws -> Void)?
    @ObservationIgnored public var release: (@MainActor () async -> Void)?
    @ObservationIgnored public var launchTUN: (@MainActor () async throws -> Void)?
    @ObservationIgnored public var releaseTUN: (@MainActor () async -> Void)?
    // A Core replacement also calls releaseTUN. Only the enclosing power
    // operation knows when the user's TUN session has actually ended.
    @ObservationIgnored public var finishTUN: (@MainActor (_ resumeDNS: Bool) -> Void)?
    private enum Operation: Equatable { case adding(CaptureMode), restoringTUN }
    private var operation: Operation?
    public var restoringTUN: Bool { operation == .restoringTUN }
    public var addingCapture: Bool { operation != nil }

    // Only verified starts commit a target. Pausing a listener does not
    // withdraw it. The running phase is a projection for existing UI clients.
    private var desiredCapture: Set<CaptureMode> {
        didSet {
            if !usingTUN { tunWait = nil }
            if phase == .running || phase == .localOnly {
                let next: Phase = capturing ? .running : .localOnly
                if phase != next { phase = next }
            }
        }
    }
    public var bothActive: Bool { desiredCapture.count == 2 }
    public var usingSystem: Bool { desiredCapture.contains(.system) }
    public var usingTUN: Bool { desiredCapture.contains(.tun) }
    public var capturing: Bool { !desiredCapture.isEmpty }
    public var supportsTUN: Bool { launchTUN != nil }
    public enum TUNWait { case network, remount }
    public private(set) var tunWait: TUNWait?
    public var waitingForTUN: Bool { tunWait != nil }
    public struct ProxyConflict: Error { public init() {} }
    public var supportsSystem: Bool { acquire != nil }

    func previewCapture(_ mode: CaptureMode) {
        if !localRuntime && capturing && !bothActive { desiredCapture = [mode] }
    }

    public func lostCapture() {
        desiredCapture.remove(.system)
    }

    public func waitForTUN(_ reason: TUNWait) {
        if usingTUN { tunWait = reason }
    }

    public func restoreTUN(keepWaiting: @escaping @MainActor (Error) -> Bool) {
        guard waitingForTUN, capturing, !stopping, !addingCapture, let launchTUN else { return }
        operation = .restoringTUN
        pending = Task {
            defer {
                operation = nil
                if !stopping { pending = nil }
            }
            do {
                try Task.checkCancellation()
                try await launchTUN()
                tunWait = nil
            } catch {
                if !Task.isCancelled && !keepWaiting(error) { lostTUN() }
            }
        }
    }

    public func lostTUN() { endTUN(resumeDNS: false) }

    private func endTUN(resumeDNS: Bool) {
        guard usingTUN else { return }
        desiredCapture.remove(.tun)
        finishTUN?(resumeDNS)
    }

    public func terminated() {
        guard localRuntime, !stopping else { return }
        started = nil
        // A TUN failure must retry the selected capture, not silently
        // start just the local listener on the next power action.
        failedLocalStart = !usingTUN
        if usingTUN { finishTUN?(false) }
        desiredCapture = []
        phase = .failed
    }

    public func stop() {
        guard !stopping else { return }
        if let shutdown {
            guard phase != .stopped else { return }
            let endingTUN = usingTUN || startingTUN
            stopping = true
            let previous = pending
            previous?.cancel()
            pending = Task {
                await previous?.value
                await release?()
                if usingTUN { await releaseTUN?() }
                await shutdown()
                desiredCapture = []
                startingTarget = nil
                started = nil
                failedLocalStart = false
                pending = nil
                stopping = false
                phase = .stopped
                if endingTUN { finishTUN?(true) }
            }
            return
        }
        failedLocalStart = false
        desiredCapture = []
        pending?.cancel()
        pending = nil
        startingTarget = nil
        started = nil
        phase = .stopped
    }

    public func waitUntilStopped() async {
        if stopping { await pending?.value }
    }

    func startLocal(onConflict: ((ListenerConflict) -> Void)? = nil) {
        guard phase == .stopped || phase == .failed else { return }
        begin(.localOnly, onConflict: onConflict)
    }

    public func restart() {
        guard started != nil else { return }
        if localRuntime { restartLocal?(); return }
        let target = phase
        let tun = usingTUN
        stop()
        begin(target, tun: tun)
    }

    func disable(_ mode: CaptureMode?, keepLocal: Bool) {
        guard capturing, !stopping, !addingCapture || restoringTUN else { return }
        let keepOther = bothActive && mode != nil
        if !keepOther && !keepLocal { stop(); return }
        if !localRuntime {
            if let mode { desiredCapture.remove(mode) } else { desiredCapture = [] }
            return
        }
        let removeSystem = mode != .tun && usingSystem
        let removeTUN = mode != .system && usingTUN
        stopping = true
        let restore = restoringTUN ? pending : nil
        if removeTUN { restore?.cancel() }
        pending = Task {
            await restore?.value
            if removeSystem { await release?(); lostCapture() }
            if removeTUN { await releaseTUN?(); endTUN(resumeDNS: true) }
            pending = nil
            stopping = false
        }
    }

    public func toggle(keepLocal: Bool = false) {
        if supportsSystem {
            guard !stopping else { return }
            if capturing { disable(nil, keepLocal: keepLocal) }
            else if startingTarget != nil { stop() }
            else { activate { true } }
            return
        }
        if localRuntime {
            if phase == .localOnly || startingTarget != nil { stop() } else { startLocal() }
            return
        }
        switch phase {
        case .running where keepLocal: desiredCapture = []
        case .localOnly: desiredCapture = [.system]
        case .starting, .running: stop()
        case .stopped, .failed: begin(.running)
        }
    }

    // Preference changes are committed after the requested mode is verified.
    func activate(tun: Bool = false, onConflict: ((ListenerConflict) -> Void)? = nil,
                  onReady: (@MainActor () -> Void)? = nil, commit: @escaping @MainActor () -> Bool) {
        if capturing {
            guard !stopping, !addingCapture, !bothActive, tun != usingTUN,
                  !localRuntime || (supportsTUN && supportsSystem) else { return }
            if !localRuntime {
                if commit() { desiredCapture.insert(tun ? .tun : .system) }
                return
            }
            operation = .adding(tun ? .tun : .system)
            pending = Task {
                defer {
                    operation = nil
                    if !stopping { pending = nil }
                    if tun && !usingTUN && !stopping { finishTUN?(true) }
                }
                do {
                    try Task.checkCancellation()
                    if tun { try await launchTUN?() } else { try await acquire?() }
                    guard !Task.isCancelled, capturing, commit() else {
                        if tun { await releaseTUN?() } else { await release?() }
                        return
                    }
                    desiredCapture.insert(tun ? .tun : .system)
                } catch {
                    // The existing listener and the other lease are still owned.
                    return
                }
            }
            return
        }
        if supportsSystem {
            guard phase == .stopped || phase == .failed || phase == .localOnly else { return }
            guard !tun || supportsTUN else { return }
            begin(.running, tun: tun, onConflict: onConflict, onReady: onReady, commit: commit)
            return
        }
        guard !localRuntime else { return }
        switch phase {
        case .stopped, .failed: begin(.running, tun: tun, commit: commit)
        case .localOnly, .running:
            if commit() { desiredCapture = [tun ? .tun : .system] }
        case .starting: break
        }
    }

    private func begin(_ target: Phase, tun: Bool = false, onConflict: ((ListenerConflict) -> Void)? = nil,
                       onReady: (@MainActor () -> Void)? = nil, commit: @escaping @MainActor () -> Bool = { true }) {
        guard !stopping else { return }
        failedLocalStart = false
        startingTarget = (target, tun)
        phase = .starting(1)
        let alreadyLocal = started != nil
        pending = Task {
            var ready = alreadyLocal
            var mounted = false
            var proxyConflict = false
            do {
                if tun, let launchTUN {
                    try Task.checkCancellation()
                    try await launchTUN()
                    mounted = true
                } else if let launch {
                    if !alreadyLocal { try await launch() }
                    ready = true
                    try Task.checkCancellation()
                    if target == .running { try await acquire?() }
                } else {
                    for count in 2...3 {
                        try await Task.sleep(for: step)
                        try Task.checkCancellation()
                        phase = .starting(count)
                    }
                    try await start()
                }
                try Task.checkCancellation()
                guard commit() else { throw CancellationError() }
                desiredCapture = target == .running ? [tun ? .tun : .system] : []
                if !alreadyLocal { started = Date() }
                phase = target
            } catch {
                guard !Task.isCancelled else { return }
                if tun {
                    if mounted { await releaseTUN?() }
                    if !alreadyLocal { await shutdown?() }
                    guard !Task.isCancelled else { return }
                    phase = alreadyLocal ? .localOnly : .failed
                } else if ready && supportsSystem {
                    proxyConflict = error is ProxyConflict
                    await release?()
                    guard !Task.isCancelled else { return }
                    if started == nil { started = Date() }
                    phase = .localOnly
                } else {
                    failedLocalStart = target == .localOnly
                    phase = .failed
                }
                if !alreadyLocal, let conflict = error as? ListenerConflict { onConflict?(conflict) }
            }
            startingTarget = nil
            pending = nil
            if tun && !usingTUN { finishTUN?(true) }
            if phase == target || proxyConflict { onReady?() }
        }
    }
}
