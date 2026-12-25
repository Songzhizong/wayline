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
    @ObservationIgnored public var releaseTUN: (@MainActor () async -> Void)?
    public private(set) var addingCapture = false
    public private(set) var bothActive = false
    public var usingSystem: Bool { capturing && (!usingTUN || bothActive) }
    public var supportsTUN: Bool { launchTUN != nil }
    public private(set) var usingTUN = false
    public var supportsSystem: Bool { acquire != nil }

    func previewCapture(_ mode: CaptureMode) {
        if !localRuntime && capturing && !bothActive { usingTUN = mode == .tun }
    }

    public func lostCapture() {
        guard capturing else { return }
        if usingTUN { bothActive = false }
        else { phase = .localOnly }
    }

    public func lostTUN() {
        guard usingTUN else { return }
        usingTUN = false
        if !bothActive && capturing { phase = .localOnly }
        bothActive = false
    }

    public func terminated() {
        guard localRuntime, !stopping else { return }
        started = nil
        // A TUN failure must retry the selected capture, not silently
        // start just the local listener on the next power action.
        failedLocalStart = !usingTUN
        bothActive = false
        usingTUN = false
        phase = .failed
    }

    public var capturing: Bool { phase == .running }

    public func stop() {
        guard !stopping else { return }
        if let shutdown {
            guard phase != .stopped else { return }
            stopping = true
            let previous = pending
            previous?.cancel()
            pending = Task {
                await previous?.value
                await release?()
                if usingTUN { await releaseTUN?() }
                await shutdown()
                bothActive = false
                usingTUN = false
                startingTarget = nil
                started = nil
                failedLocalStart = false
                pending = nil
                stopping = false
                phase = .stopped
            }
            return
        }
        failedLocalStart = false
        bothActive = false
        usingTUN = false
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
        let tun = usingTUN
        stop()
        begin(target, tun: tun)
    }

    func disable(_ mode: CaptureMode?, keepLocal: Bool) {
        guard capturing, !stopping, !addingCapture else { return }
        let keepOther = bothActive && mode != nil
        if !keepOther && !keepLocal { stop(); return }
        if !localRuntime {
            usingTUN = keepOther && mode == .system
            bothActive = false
            if !keepOther { phase = .localOnly }
            return
        }
        let removeSystem = mode != .tun && usingSystem
        let removeTUN = mode != .system && usingTUN
        stopping = true
        pending = Task {
            if removeSystem { await release?(); lostCapture() }
            if removeTUN { await releaseTUN?(); lostTUN() }
            pending = nil
            stopping = false
            if !keepOther { phase = .localOnly }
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
        case .running where keepLocal: phase = .localOnly
        case .localOnly: phase = .running
        case .starting, .running: stop()
        case .stopped, .failed: begin(.running)
        }
    }

    // Preference changes are committed after the requested mode is verified.
    func activate(tun: Bool = false, commit: @escaping @MainActor () -> Bool) {
        if capturing {
            guard !stopping, !addingCapture, !bothActive, tun != usingTUN,
                  !localRuntime || (supportsTUN && supportsSystem) else { return }
            if !localRuntime {
                if commit() { usingTUN = true; bothActive = true }
                return
            }
            addingCapture = true
            pending = Task {
                defer {
                    addingCapture = false
                    if !stopping { pending = nil }
                }
                do {
                    try Task.checkCancellation()
                    if tun { try await launchTUN?() } else { try await acquire?() }
                    guard !Task.isCancelled, capturing, commit() else {
                        if tun { await releaseTUN?() } else { await release?() }
                        return
                    }
                    usingTUN = true
                    bothActive = true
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
            begin(.running, tun: tun, commit: commit)
            return
        }
        guard !localRuntime else { return }
        switch phase {
        case .stopped, .failed: begin(.running, tun: tun, commit: commit)
        case .localOnly, .running:
            if commit() { usingTUN = tun; phase = .running }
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
                usingTUN = tun
                if !alreadyLocal { started = Date() }
                phase = target
            } catch {
                guard !Task.isCancelled else { return }
                if tun {
                    if usingTUN { await releaseTUN?() }
                    usingTUN = false
                    if !alreadyLocal { await shutdown?() }
                    guard !Task.isCancelled else { return }
                    phase = alreadyLocal ? .localOnly : .failed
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
