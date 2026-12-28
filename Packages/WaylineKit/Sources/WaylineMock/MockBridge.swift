import Foundation
import WaylineApplication
import WaylineCoreSPI
import WaylineRuntimeAPI
import WaylineDomain

/// An in-memory session for exercising the runtime without opening a listener.
public struct MockBridge: CoreBridge {
    public static let descriptor = CoreDescriptor(name: "Mock", version: "模拟")
    public static func preview(_ rule: PersonalRule, target: String) -> String? { nil }

    public struct Candidate: Sendable {
        let mode: RoutingMode
        let listeners: ProxySettings
        let profile: String
    }

    public struct State: CoreState {
        public let status: RuntimeStatus

        public func sameAuthentication(_ input: RuntimeConfiguration) -> Bool {
            input.matchesAuthentication(listeners: status.listeners, login: nil)
        }
    }

    public init() {}

    public func prepare(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
                        reusing: State?) async throws -> Preparation<Candidate, State> {
        guard input.settings.proxy.credentialID == nil, input.login == nil else { throw RuntimeFailure.invalid }
        return .ready(Candidate(mode: input.configuration.mode, listeners: input.settings.proxy, profile: profile))
    }

    public func install(_ candidate: Candidate, replacing previous: State?, restart: Bool) async throws -> State {
        let old = restart ? nil : previous?.status
        return State(status: RuntimeStatus(session: old?.session ?? UUID(), revision: UUID(), mode: candidate.mode,
            listeners: candidate.listeners, udp: false, profile: candidate.profile, since: .now,
            sessionStarted: old?.sessionStarted ?? .now))
    }

    public func restore(_ previous: State, after failed: Candidate,
                        isCurrent: @Sendable () async -> Bool) async throws -> State {
        guard await isCurrent() else { throw RuntimeFailure.failed }
        let old = previous.status
        return try await install(Candidate(mode: old.mode, listeners: old.listeners, profile: old.profile),
                                 replacing: nil, restart: true)
    }

    public func stop() async {}

    public func latencyMilliseconds(for node: ProxyNode, in state: State) async throws -> Int? {
        try await MockEngine().latencyMilliseconds(for: node)
    }

    public func close(_ id: UUID, in state: State) async throws {}

    public func checkService(_ target: ServiceTarget, in state: State) async throws -> ServiceResult {
        ServiceResult(ServiceResult.classify(code: 200, expected: target.expected), milliseconds: 120, code: 200, outlet: .init(.proxy, "模拟"))
    }

    public func snapshot(_ state: State, eventsAfter eventID: UInt64) async throws -> CoreSnapshot {
        CoreSnapshot(rows: [], events: [], upload: 0, download: 0)
    }
}

extension MockBridge {
    public func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, in state: State) async throws -> ServiceProbe {
        return { [self] path in
            try await Task.sleep(for: .milliseconds(350))
            let ids: [String]
            switch path {
            case .current: ids = []
            case .direct: ids = ["builtin:DIRECT"]
            case .fixed(let id), .group(let id): ids = [id]
            }
            return ServiceComparison(try await checkService(target, in: state), hops: [.init(code: 200, identities: ids)])
        }
    }
}
