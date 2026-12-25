import Foundation
import Observation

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
    private var startingTarget: Phase?
    public private(set) var failedLocalStart = false
    public var retainingLocal: Bool { phase == .localOnly || startingTarget == .localOnly }
    private let start: @Sendable () async throws -> Void
    private let step: Duration
    @ObservationIgnored private var pending: Task<Void, Never>?

    public init(started: Date? = nil, step: Duration = .milliseconds(220),
                start: @escaping @Sendable () async throws -> Void) {
        self.started = started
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
    public private(set) var restoringLocalAfterTUN = false
    public var supportsTUN: Bool { launchTUN != nil }
    public private(set) var usingTUN = false
    public var supportsSystem: Bool { acquire != nil }

    public func lostCapture() {
        if capturing && !stopping { phase = .localOnly }
    }

    public func terminated() {
        guard localRuntime, !stopping else { return }
        started = nil
        // A TUN failure must retry the selected capture, not silently
        // start just the local listener on the next power action.
        failedLocalStart = !usingTUN
        usingTUN = false
        phase = .failed
    }

    public var capturing: Bool { phase == .running }

    public func stop() { stop(retainLocal: false) }

    private func stop(retainLocal: Bool) {
        guard !stopping else { return }
        if let shutdown {
            guard phase != .stopped else { return }
            stopping = true
            let previous = pending
            previous?.cancel()
            pending = Task {
                await previous?.value
                await release?()
                await shutdown()
                usingTUN = false
                startingTarget = nil
                started = nil
                failedLocalStart = false
                pending = nil
                stopping = false
                phase = .stopped
                if retainLocal { startLocal() }
            }
            return
        }
        failedLocalStart = false
        pending?.cancel()
        pending = nil
        startingTarget = nil
        started = nil
        phase = .stopped
    }

    public func waitUntilStopped() async {
        if stopping { await pending?.value }
    }

    func startLocal() {
        guard phase == .stopped || phase == .failed else { return }
        begin(.localOnly)
    }

    public func restart() {
        guard started != nil else { return }
        if localRuntime { restartLocal?(); return }
        let target = phase
        stop()
        begin(target)
    }

    public func toggle(keepLocal: Bool = false) {
        if supportsSystem {
            guard !stopping else { return }
            if capturing && usingTUN {
                stop(retainLocal: keepLocal)
            } else if capturing && keepLocal {
                stopping = true
                pending = Task {
                    await release?()
                    phase = .localOnly
                    pending = nil
                    stopping = false
                }
            } else if capturing || startingTarget != nil { stop() }
            else { activate { true } }
            return
        }
        if localRuntime {
            if phase == .localOnly || startingTarget != nil { stop() } else { startLocal() }
            return
        }
        switch phase {
        case .running where keepLocal: phase = .localOnly
        case .localOnly: phase = .running
        case .starting, .running: stop()
        case .stopped, .failed: begin(.running)
        }
    }

    // Preference changes are committed after the requested mode is verified.
    func activate(tun: Bool = false, commit: @escaping @MainActor () -> Bool) {
        if supportsSystem {
            guard phase == .stopped || phase == .failed || phase == .localOnly else { return }
            guard !tun || supportsTUN else { return }
            begin(.running, tun: tun, commit: commit)
            return
        }
        guard !localRuntime else { return }
        switch phase {
        case .stopped, .failed: begin(.running, commit: commit)
        case .localOnly, .running:
            if commit() { phase = .running }
        case .starting: break
        }
    }

    private func begin(_ target: Phase, tun: Bool = false, commit: @escaping @MainActor () -> Bool = { true }) {
        guard !stopping else { return }
        failedLocalStart = false
        startingTarget = target
        phase = .starting(1)
        let alreadyLocal = started != nil
        pending = Task {
            var ready = alreadyLocal
            do {
                if tun, let launchTUN {
                    // A grant owns its core and DNS child. Never attach it to
                    // an existing proxy or publish the system proxy in parallel.
                    if alreadyLocal {
                        await shutdown?()
                        started = nil
                    }
                    ready = false
                    try Task.checkCancellation()
                    try await launchTUN()
                    usingTUN = true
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
                if !alreadyLocal || tun { started = Date() }
                phase = target
            } catch {
                guard !Task.isCancelled else { return }
                if tun {
                    if usingTUN { await shutdown?() }
                    usingTUN = false
                    guard !Task.isCancelled else { return }
                    started = nil
                    restoringLocalAfterTUN = alreadyLocal
                    defer { restoringLocalAfterTUN = false }
                    if alreadyLocal, let launch, (try? await launch()) != nil {
                        guard !Task.isCancelled else { return }
                        started = Date()
                        phase = .localOnly
                    } else {
                        phase = .failed
                    }
                } else if ready && supportsSystem {
                    await release?()
                    guard !Task.isCancelled else { return }
                    if started == nil { started = Date() }
                    phase = .localOnly
                } else {
                    failedLocalStart = target == .localOnly
                    phase = .failed
                }
            }
            startingTarget = nil
            pending = nil
        }
    }
}
