import Foundation
import WaylineDomain

public enum LogReason: Codable, Sendable, Equatable {
    case timeout, network, invalid, tooLarge, credentials, storage, fileRead, insecureRedirect, http(Int)
    case stale, encryptedData, conflict, port, capture, dns, settings, interface, unavailable, rateLimited
    case automatic, manual, launch, restore, listener

    fileprivate var reportCode: String {
        switch self {
        case .http(let code): (100...599).contains(code) ? "HTTP \(code)" : "HTTP"
        case .timeout, .network, .invalid, .tooLarge, .credentials, .storage, .fileRead, .insecureRedirect,
             .stale, .encryptedData, .conflict, .port, .capture, .dns, .settings, .interface, .unavailable,
             .rateLimited, .automatic, .manual, .launch, .restore, .listener:
            String(describing: self)
        }
    }

    public var title: String {
        switch self {
        case .timeout: String(localized: "连接超时")
        case .network: String(localized: "网络或证书错误", table: "Logs")
        case .invalid: String(localized: "内容校验失败", table: "Logs")
        case .tooLarge: String(localized: "文件过大", table: "Logs")
        case .credentials: String(localized: "凭据不可用", table: "Logs")
        case .storage: String(localized: "存储失败", table: "Logs")
        case .fileRead: String(localized: "文件读取失败", table: "Logs")
        case .insecureRedirect: String(localized: "不安全的重定向", table: "Logs")
        case .http: reportCode
        case .stale: String(localized: "版本已变化", table: "Logs")
        case .encryptedData: String(localized: "加密数据无法验证", table: "Logs")
        case .conflict: String(localized: "存在引用冲突", table: "Logs")
        case .port: String(localized: "监听端口", table: "Logs")
        case .capture: String(localized: "网络接管")
        case .dns: "DNS"
        case .settings: String(localized: "参数设置", table: "Logs")
        case .interface: String(localized: "网络接口", table: "Logs")
        case .unavailable: String(localized: "服务不可用")
        case .rateLimited: String(localized: "请求过于频繁", table: "Logs")
        case .automatic: String(localized: "自动")
        case .manual: String(localized: "手动")
        case .launch: String(localized: "启动")
        case .restore: String(localized: "恢复")
        case .listener: String(localized: "本地代理")
        }
    }

    public static func classify(_ error: Error) -> Self {
        if let failure = error as? Subscription.Failure {
            switch failure {
            case .http(let code): return (100...599).contains(code) ? .http(code) : .network
            case .network: return .network
            case .fileRead: return .fileRead
            case .invalid: return .invalid
            case .tooLarge: return .tooLarge
            case .credentials: return .credentials
            case .storage: return .storage
            case .insecureRedirect: return .insecureRedirect
            }
        }
        if let issue = error as? SourceIssue { return issue == .stale ? .stale : .invalid }
        if error is CredentialFailure { return .credentials }
        if error is SettingsFileChanged { return .stale }
        return .storage
    }
}

/// Resource IDs are for live navigation only. The disk adapter replaces them with opaque fingerprints.
public struct AppLogRecord: Sendable {
    public enum Content: Sendable {
        case application(ApplicationEvent)
        case mihomo(LogLevel, String)
    }
    public let content: Content
    public var level: LogLevel {
        switch content {
        case .application(let event): event.level
        case .mihomo(let level, _): level
        }
    }
    public var category: LogCategory {
        switch content {
        case .application(let event): return event.category
        case .mihomo(_, let text):
            if text.hasPrefix("[DNS]") { return .dns }
            if text.hasPrefix("[TCP]") || text.hasPrefix("[UDP]") { return .connection }
            return .system
        }
    }
    var messageBytes: Int {
        if case .mihomo(_, let message) = content { return message.utf8.count }
        return 0
    }
    public let date: Date
    public let session: UUID?
    public let operation: UUID?
    public let resource: UUID?
    public let reason: LogReason?

    public init(_ event: ApplicationEvent, date: Date, session: UUID?, operation: UUID?,
                resource: UUID? = nil, reason: LogReason? = nil) {
        content = .application(event)
        self.date = date
        self.session = session
        self.operation = operation
        self.resource = resource
        self.reason = reason
    }

    // Recheck untrusted history as well as live messages. Only the core knows
    // configured secret values. Never include free-form text in safe output.
    private static let runtimeName = try! NSRegularExpression(pattern: #"\bwl_(?:n|c|g|p|sr|rp)_[a-f0-9]{32}\b"#)
    private static let sensitive = try! NSRegularExpression(
        pattern: #"(?i)pass(word|wd|phrase)|token|secret|authorization|authentication|cookie|private[-_ ]?key|pre[-_ ]?shared[-_ ]?key|api[-_ ]?key|credential|bearer\s|basic\s|-----BEGIN|://|@|[?&][^ ]+=|\b(auth|psk|uuid|pwd|pass|key)\b|[a-z0-9_+/=-]{32,}|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}|[[:cntrl:]]|密码|令牌|私钥"#)

    public init(mihomo message: String, level: LogLevel, date: Date, session: UUID) {
        let candidate = !message.isEmpty && message.utf8.count <= 4096 ? message : "[redacted]"
        let checked = Self.runtimeName.stringByReplacingMatches(in: candidate, range: NSRange(candidate.startIndex..., in: candidate), withTemplate: " ")
        let safe = Self.sensitive.firstMatch(in: checked, range: NSRange(checked.startIndex..., in: checked)) == nil
        content = .mihomo(level, safe ? candidate : "[redacted]")
        self.date = date
        self.session = session
        operation = nil
        resource = nil
        reason = nil
    }

    func entry(id: Int, link: LogLink?) -> LogEvent {
        switch content {
        case .mihomo(let level, let text):
            let message: String
            let reportLabel: String?
            switch text {
            case "[TCP] SSH host mismatch":
                reportLabel = "ssh_host_mismatch"
                message = String(localized: "SSH 服务器身份不匹配，已停止连接。请重新核实主机公钥。", table: "Logs")
            case "[TCP] SSH login failed":
                reportLabel = "ssh_login_failed"
                message = String(localized: "SSH 登录失败。请检查用户名和登录凭据。", table: "Logs")
            case "[TCP] SSH channel rejected":
                reportLabel = "ssh_channel_rejected"
                message = String(localized: "SSH 转发请求被拒绝。请检查转发权限和目标是否可达。", table: "Logs")
            default:
                message = text
                reportLabel = nil
            }
            return LogEvent(id: id, date: date, source: .core, level: level, category: category,
                            message: message, operation: nil, link: nil, detail: nil, session: session, isMihomo: true, reportLabel: reportLabel)
        case .application(let event):
            let message = Bundle.main.localizedLabel(event.message.description, table: "Logs") + (reason.map { " · " + $0.title } ?? "")
            return LogEvent(id: id, date: date, source: .app, level: event.level, category: event.category,
                            message: message, operation: operation, link: link ?? event.destination, detail: nil,
                            session: session, resource: resource, reportLabel: event.rawValue + (reason.map { " · " + $0.reportCode } ?? ""))
        }
    }
}

/// The next read ends at the start of the oldest returned line, regardless of timestamp ties.
public struct LogCursor: Sendable, Equatable {
    public let day: String
    public let segment, offset, consumed: Int
    public let inode: UInt64
    public init(day: String, segment: Int, offset: Int, consumed: Int, inode: UInt64) {
        self.day = day
        self.segment = segment
        self.offset = offset
        self.consumed = consumed
        self.inode = inode
    }
}

public struct AppLogHistory: Sendable {
    public let events: [LogEvent]
    public let cursor: LogCursor?
    public var truncated: Bool { cursor != nil }
    public let skipped: Bool
    public init(newestFirst: [AppLogRecord], cursor: LogCursor?, skipped: Bool, consumed: Int) {
        self.cursor = cursor
        self.skipped = skipped
        events = newestFirst.enumerated().reversed().map { index, record in
            record.entry(id: -(consumed + index + 1), link: nil)
        }
    }
}

public protocol AppLogRepository: Sendable {
    func appendLogs(_ records: [AppLogRecord], preferences: AdvancedSettings, now: Date) throws -> Bool
    func history(before: Date?, limit: Int, cursor: LogCursor?,
                 cancelled: @Sendable () -> Bool) throws -> AppLogHistory
    func clearLogs() throws
}
