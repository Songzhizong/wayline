import Foundation
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

/// Defer parsing and rule attribution until the runtime encounters a new connection ID.
public struct CoreObservation: Sendable {
    public let id: UUID
    public let uploaded, downloaded: Int
    public let resolve: @Sendable () -> Connection

    public init(id: UUID, uploaded: Int, downloaded: Int, resolve: @escaping @Sendable () -> Connection) {
        self.id = id
        self.uploaded = uploaded
        self.downloaded = downloaded
        self.resolve = resolve
    }
}

/// Rows are contiguous and end at cursor. A missing prefix means overflow.
public struct ClosedTraffic: Sendable {
    public let cursor: UInt64
    public let rows: [(flow: CoreObservation, ended: Date)]

    public init(cursor: UInt64, rows: [(CoreObservation, Date)]) {
        self.cursor = cursor
        self.rows = rows
    }
}

public struct CoreSnapshot: Sendable {
    package var removedChoices = [String: String]()
    public let rows: [CoreObservation]
    public let events: [CoreEvent]
    public let upload, download: Int64

    public init(rows: [CoreObservation], events: [CoreEvent], upload: Int64, download: Int64) {
        self.rows = rows
        self.events = events
        self.upload = upload
        self.download = download
    }
}

public protocol CoreState: Sendable {
    var status: RuntimeStatus { get }
    func retiringChoices(_ removed: [String: String]) throws -> Self
    /// A privileged grant ends when its specific child exits, even without another sample.
    var grantTermination: Task<Void, Never>? { get }
    func sameAuthentication(_ input: RuntimeConfiguration) -> Bool
}

public extension CoreState {
    func retiringChoices(_ removed: [String: String]) throws -> Self { self }
    var grantTermination: Task<Void, Never>? { nil }
}

public enum Preparation<Candidate: Sendable, State: CoreState>: Sendable {
    case verified(State)
    case ready(Candidate)
}

/// Only report rejection when the previous state has been verified intact.
/// Other installation errors require shutdown before reuse.
public struct CoreRejection: Error {
    public let reason: RuntimeFailure
    public init(_ reason: RuntimeFailure) { self.reason = reason }
}

/// One bridge per session. Preparation must leave the running service intact.
/// Candidate and State keep compiled secrets and control handles private to the implementation.
public protocol CoreBridge: CoreDefinition {
    nonisolated var tunGrant: TUNGrant? { get }
    associatedtype Candidate: Sendable
    associatedtype State: CoreState

    func prepare(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
                 reusing: State?) async throws -> Preparation<Candidate, State>
    func install(_ candidate: Candidate, replacing: State?, restart: Bool) async throws -> State
    /// Only restore resources still authorized by the failed candidate.
    /// Recheck the host grant immediately before starting the listener.
    func restore(_ previous: State, after failed: Candidate,
                 isCurrent: @Sendable () async -> Bool) async throws -> State
    /// Publish side effects only after the session has accepted the verified state.
    func didActivate(_ state: State)
    func stop() async
    func latencyMilliseconds(for node: ProxyNode, in state: State) async throws -> Int?
    func measurement(extra: RuntimeConfiguration?, aliases: [String: String], test: KernelSettings.SpeedTest, in state: State) async throws -> NodeMeasurement
    func close(_ id: UUID, in state: State) async throws
    func exitLookup(_ query: ExitQuery, in state: State) async throws -> ExitReply
    func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, in state: State) async throws -> ServiceProbe
    func checkService(_ target: ServiceTarget, in state: State) async throws -> ServiceResult
    func ruleHits(in state: State) async throws -> [UUID: UInt64]
    func providerGroup(_ group: ProxyGroup, in state: State) async throws -> ProxyGroup?
    func ruleStatistics(in state: State) async throws -> [UUID: RuleHits]
    func resetTraffic(_ token: UUID?, in state: State) async throws
    func closedTraffic(_ token: UUID, after cursor: UInt64, in state: State) async throws -> ClosedTraffic
    func snapshot(_ state: State, eventsAfter eventID: UInt64) async throws -> CoreSnapshot
}

public extension CoreBridge {
    func resetTraffic(_ token: UUID?, in state: State) async throws { throw RuntimeFailure.unavailable }
    func closedTraffic(_ token: UUID, after cursor: UInt64, in state: State) async throws -> ClosedTraffic {
        throw RuntimeFailure.unavailable
    }
    func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, in state: State) async throws -> ServiceProbe {
        throw RuntimeFailure.unavailable
    }
    var tunGrant: TUNGrant? { nil }
    func didActivate(_ state: State) {}
    func measurement(extra: RuntimeConfiguration?, aliases: [String: String], test: KernelSettings.SpeedTest, in state: State) async throws -> NodeMeasurement {
        throw RuntimeFailure.unavailable
    }
    func ruleHits(in state: State) async throws -> [UUID: UInt64] { [:] }
    func providerGroup(_ group: ProxyGroup, in state: State) async throws -> ProxyGroup? { nil }
    func ruleStatistics(in state: State) async throws -> [UUID: RuleHits] { [:] }
    func exitLookup(_ query: ExitQuery, in state: State) async throws -> ExitReply { throw RuntimeFailure.unavailable }
}
