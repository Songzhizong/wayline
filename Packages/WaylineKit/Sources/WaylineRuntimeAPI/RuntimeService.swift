import Foundation
import WaylineApplication
import WaylineDomain

public struct CoreDescriptor: Sendable, Equatable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

/// Available even before a session starts. Preview never reads live configuration.
public protocol CoreDefinition: Sendable {
    static var descriptor: CoreDescriptor { get }
    static func preview(_ rule: PersonalRule, target: String) -> String?
}

public enum RuntimeFailure: String, LocalizedError {
    case scope = "当前内核会话不支持此运行方式。"
    case invalid = "内核拒绝了运行配置，请检查规则和出口。"
    case mismatch = "内核运行状态与候选配置不一致。"
    case unavailable = "内核未就绪或当前版本未加载此资源。"
    case releasePending = "正在确认系统代理已撤销，确认后将重新应用配置。"
    case restored = "新配置应用失败，已重新启动上一份有效配置。"
    case failed = "无法确认本地代理状态，已停止服务。请检查端口和认证后重试。"
    case alreadyRunning = "已有本地代理实例正在运行。"
    case untrustedCore = "内核签名或文件摘要不匹配，请重新安装。"
    case environmentUnavailable = "无法创建内核运行环境。"
    case startupTimeout = "等待内核启动超时。"
    case providerSelection = "代理集合的指定出口不可用，请在代理页重新选择。"
    case providerFailed = "无法加载代理集合，请检查下载地址、文件权限和节点格式后重试。"
    case startupFailed = "内核启动失败，请检查监听端口和运行配置。"
    case controllerUnavailable = "内核状态暂时不可用，正在复查。"
    case communication = "读取配置或验证本地代理失败，请检查来源、认证及监听端口。"
    public var errorDescription: String? { NSLocalizedString(rawValue, tableName: "Runtime", comment: "") }

    package var isStartupFailure: Bool {
        switch self {
        case .alreadyRunning, .untrustedCore, .environmentUnavailable, .startupTimeout, .startupFailed, .providerFailed, .providerSelection: true
        default: false
        }
    }

    // Never propagate vendor errors, raw configuration or controller responses to the app.
    package static func sanitized(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is RuntimeFailure, is ListenerConflict, is CompilationDiagnostic: error
        default: RuntimeFailure.communication
        }
    }
}

public struct RuntimeStatus: Sendable {
    public package(set) var removedChoices = [String: String]()
    public let session, revision: UUID
    public let mode: RoutingMode
    public let listeners: ProxySettings
    public let udp: Bool
    public let profile: String
    public let since, sessionStarted: Date

    public init(session: UUID, revision: UUID, mode: RoutingMode, listeners: ProxySettings,
                udp: Bool, profile: String, since: Date, sessionStarted: Date) {
        self.session = session
        self.revision = revision
        self.mode = mode
        self.listeners = listeners
        self.udp = udp
        self.profile = profile
        self.since = since
        self.sessionStarted = sessionStarted
    }
}

public struct DialIssue: Sendable, Equatable, Identifiable {
    public enum Reason: String, Sendable {
        case timeout, resolution, refused, unreachable, closed, certificate, failed
    }

    public let id: UInt64
    public let date: Date
    public let source: String
    public let process: Connection.Process?
    public let isLAN: Bool
    public let target: String
    public let outlet: String?
    public let attempts: Int
    public let reason: Reason
    public let retried: Bool

    public init(id: UInt64, date: Date, source: String, target: String, outlet: String?,
                attempts: Int, reason: Reason, retried: Bool, process: Connection.Process?, isLAN: Bool) {
        self.process = process
        self.isLAN = isLAN
        self.id = id
        self.date = date
        self.source = source
        self.target = target
        self.outlet = outlet
        self.attempts = attempts
        self.reason = reason
        self.retried = retried
    }
}

public struct CoreEvent: Sendable {
    public enum Kind: Sendable, Equatable {
        case dial(DialIssue)
        case listenersReady, configurationReloaded, selectionChanged, connectionClosed, debug, info, warning, error
    }
    public let id: UInt64
    public let kind: Kind
    public let message: String?
    public init(id: UInt64, kind: Kind, message: String? = nil) {
        self.message = message
        self.id = id
        self.kind = kind
    }
}

public struct TrafficDelta: Sendable {
    /// Attribution and cumulative counters at observation time.
    public let connection: Connection
    public let uploaded, downloaded: Int
    public let isNew: Bool

    package init(connection: Connection, uploaded: Int, downloaded: Int, isNew: Bool) {
        self.connection = connection
        self.uploaded = uploaded
        self.downloaded = downloaded
        self.isNew = isNew
    }
}

public struct TrafficBatch: Sendable {
    public let sequence: UInt64
    public let recording: UUID
    public let deltas: [TrafficDelta]
    public let dropped: UInt64
    public let incomplete: Bool

    package init(recording: UUID, sequence: UInt64, deltas: [TrafficDelta], dropped: UInt64, incomplete: Bool) {
        self.sequence = sequence
        self.recording = recording
        self.deltas = deltas
        self.dropped = dropped
        self.incomplete = incomplete
    }
}

public struct RuntimeSample: Sendable {
    public let status: RuntimeStatus
    public let rows: [Connection]
    public let events: [CoreEvent]
    public let upload, download: Int64

    public let traffic: TrafficBatch?

    package init(status: RuntimeStatus, rows: [Connection], events: [CoreEvent], upload: Int64, download: Int64,
                 traffic: TrafficBatch? = nil) {
        self.traffic = traffic
        self.status = status
        self.rows = rows
        self.events = events
        self.upload = upload
        self.download = download
    }
}

public protocol RuntimeService: ProxyEngine {
    var tunGrant: TUNGrant? { get }
    var core: any CoreDefinition.Type { get }
    var status: RuntimeStatus? { get async }
    func apply(_ input: RuntimeConfiguration, profile: String, labels: [String:String],
               restart: Bool, isCurrent: @escaping @Sendable () async -> Bool) async throws -> RuntimeStatus
    func stop() async
    func measurement(extra: RuntimeConfiguration?, aliases: [String: String], test: KernelSettings.SpeedTest, revision: UUID) async throws -> NodeMeasurement
    func close(_ ids: Set<UUID>) async throws
    func exitLookup(_ query: ExitQuery, revision: UUID) async throws -> ExitReply
    func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, revision: UUID) async throws -> ServiceProbe
    func checkService(_ target: ServiceTarget, revision: UUID) async throws -> ServiceResult
    func ruleHits(revision: UUID) async throws -> [UUID: UInt64]
    func providerGroup(_ group: ProxyGroup, revision: UUID) async throws -> ProxyGroup?
    func ruleStatistics(revision: UUID) async throws -> [UUID: RuleHits]
    /// Start a fresh window (also used for clear), or discard it. Scoped to the current core session.
    func setTrafficRecording(_ enabled: Bool) async throws
    func sample(eventsAfter id: UInt64, session: UUID?) async throws -> RuntimeSample
}

public extension RuntimeService {
    func setTrafficRecording(_ enabled: Bool) async throws { throw RuntimeFailure.unavailable }
    func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, revision: UUID) async throws -> ServiceProbe {
        throw RuntimeFailure.unavailable
    }
    func sample() async throws -> RuntimeSample { try await sample(eventsAfter: 0, session: nil) }
    var tunGrant: TUNGrant? { nil }
    func apply(_ input: RuntimeConfiguration, profile: String, labels: [String:String], restart: Bool) async throws -> RuntimeStatus {
        try await apply(input, profile: profile, labels: labels, restart: restart, isCurrent: { true })
    }

    func ruleHits(revision: UUID) async throws -> [UUID: UInt64] { [:] }
    func providerGroup(_ group: ProxyGroup, revision: UUID) async throws -> ProxyGroup? { nil }
    func ruleStatistics(revision: UUID) async throws -> [UUID: RuleHits] { [:] }
    func exitLookup(_ query: ExitQuery, revision: UUID) async throws -> ExitReply { throw RuntimeFailure.unavailable }
}
