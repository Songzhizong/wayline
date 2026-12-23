import Foundation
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

public struct CoreSnapshot: Sendable {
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
    func sameAuthentication(_ input: RuntimeConfiguration) -> Bool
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
    associatedtype Candidate: Sendable
    associatedtype State: CoreState

    func prepare(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
                 reusing: State?) async throws -> Preparation<Candidate, State>
    func install(_ candidate: Candidate, replacing: State?, restart: Bool) async throws -> State
    func restore(_ previous: State) async throws -> State
    func stop() async
    func latencyMilliseconds(for node: ProxyNode, in state: State) async throws -> Int?
    func close(_ id: UUID, in state: State) async throws
    func exitLookup(_ query: ExitQuery, in state: State) async throws -> ExitReply
    func checkService(_ target: ServiceTarget, in state: State) async throws -> ServiceResult
    func snapshot(_ state: State) async throws -> CoreSnapshot
}

public extension CoreBridge {
    func exitLookup(_ query: ExitQuery, in state: State) async throws -> ExitReply { throw RuntimeFailure.unavailable }
}
