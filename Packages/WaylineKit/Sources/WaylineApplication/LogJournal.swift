import Foundation
import WaylineDomain

public enum LogSource: String, CaseIterable, Sendable {
    case app = "应用", core = "内核", helper = "系统服务"
}
public enum LogCategory: String, CaseIterable, Sendable {
    case system = "系统", capture = "网络接管", configuration = "配置", subscription = "订阅"
    case route = "分流", connection = "连接", proxy = "代理", dns = "DNS"
}
public enum LogLevel: Int, CaseIterable, Sendable {
    case debug, info, warning, error, fatal
    public var title: String { NSLocalizedString(["调试", "信息", "警告", "错误", "致命错误"][rawValue], tableName: "Logs", comment: "") }

    public func allowed(by threshold: AdvancedSettings.Level) -> Bool {
        switch threshold {
        case .debug: true
        case .info: self != .debug
        case .warning: rawValue >= Self.warning.rawValue
        case .error: rawValue >= Self.error.rawValue
        case .silent: false
        }
    }
}

public enum LogLink: Equatable, Sendable {
    case configuration(UUID), rule(UUID), proxies, connection(UUID), setting(SettingID)
}

// Only synthetic traffic may supply network fields. No user configuration or raw errors.
public struct MockLogDetail: Equatable, Sendable {
    public let app, target, entry, transport, rule, exit, raw: String
    public init(app: String, target: String, entry: String, transport: String = "",
                rule: String = "", exit: String, raw: String = "") {
        self.app = app
        self.target = target
        self.entry = entry
        self.transport = transport
        self.rule = rule
        self.exit = exit
        self.raw = raw
    }
    public var fields: [String] { [app, target, entry, transport, rule, exit, raw] }
}

public struct LogEvent: Identifiable, Sendable {
    public let id: Int
    public let date: Date
    public let source: LogSource
    public let level: LogLevel
    public let category: LogCategory
    public let message: String
    public let operation: UUID?
    public let link: LogLink?
    public let detail: MockLogDetail?
    public internal(set) var session: UUID?
    public internal(set) var resource: UUID?

    public internal(set) var isMihomo = false
    // Only closed application events and opted-in static lifecycle labels.
    var reportLabel: String? = nil
    var reportState: DiagnosticState?
    var steps: [String] = []

    func repeats(_ other: Self) -> Bool {
        // Legacy records have neither operation nor resource identity.
        if id < 0 && operation == nil && !isMihomo { return false }
        return isMihomo == other.isMihomo && session == other.session && resource == other.resource && source == other.source && level == other.level && category == other.category &&
        message == other.message && operation == other.operation && link == other.link && detail == other.detail
    }

    public func line(redacted: Bool) -> String {
        let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
        let message = redacted && isMihomo ? "[Mihomo]" : self.message
        let prefix = "\(stamp) [\(level.title)] [\(source.rawValue)] [\(category.rawValue)] \(message)"
        guard !redacted, let detail else { return prefix }
        return ([prefix] + detail.fields.filter { !$0.isEmpty }).joined(separator: " · ")
    }
}

@MainActor
public final class LogJournal {
    private var buffer = [LogEvent]()
    private var head = 0
    private var observers = [UUID: AsyncStream<Int>.Continuation]()
    private let capacity: Int
    public private(set) var revision = 0
    public var events: [LogEvent] { events(after: -1) }
    public var oldestID: Int? { buffer.isEmpty ? nil : buffer[head].id }

    public func events(after id: Int) -> [LogEvent] {
        guard let oldestID, id < revision else { return [] }
        let offset = max(0, id - oldestID + 1)
        let start = (head + offset) % buffer.count
        if start >= head { return Array(buffer[start...]) + buffer[..<head] }
        return Array(buffer[start..<head])
    }

    public func changes() -> AsyncStream<Int> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.observers[id] = nil }
            }
            continuation.yield(revision)
        }
    }

    private func changed() {
        revision += 1
        for observer in observers.values { observer.yield(revision) }
    }
    public let disk: LogDisk?
    public let session = UUID()
    private var transaction: UUID?

    /// Only synchronous commits share this scope. Async producers pass their operation explicitly.
    public func withOperation<T>(_ id: UUID = UUID(), perform: () throws -> T) rethrows -> T {
        let previous = transaction
        transaction = id
        defer { transaction = previous }
        return try perform()
    }
    public init(capacity: Int = 10_000, repository: (any AppLogRepository)? = nil) {
        self.capacity = max(1, capacity)
        disk = repository.map { LogDisk(repository: $0) }
        disk?.onOverflow = { [weak self] count in
            guard let self else { return }
            insert(LogEvent(id: revision + 1, date: .now, source: .app, level: .warning, category: .system,
                            message: String(localized: "磁盘写入积压，已跳过 \(count) 条记录", table: "Logs"), operation: nil, link: nil, detail: nil))
        }
        disk?.onStatus = { [weak self] status, preferences in
            // Never feed storage diagnostics back into a failing writer.
            self?.append(status.message, status.category, level: status.level, preferences: preferences)
        }
    }

    public func record(_ event: ApplicationEvent, link: LogLink? = nil, operation: UUID? = nil,
                       reason: LogReason? = nil, resource: UUID? = nil,
                       date: Date = .now, preferences: AdvancedSettings) {
        let maintenance = event == .launched || event == .preferencesSaved || event == .settingsReloaded
        if maintenance { disk?.configure(preferences) }
        guard event.level.allowed(by: preferences.appLevel) else {
            if maintenance { disk?.maintain(preferences, now: date) }
            return
        }
        let target: UUID? = switch link {
        case .configuration(let id), .rule(let id): id
        default: resource
        }
        let record = AppLogRecord(event, date: date, session: session, operation: operation ?? transaction ?? UUID(),
                                  resource: target, reason: reason)
        insert(record.entry(id: revision + 1, link: link))
        if preferences.saveToDisk { disk?.write(record, preferences: preferences) }
    }

    public func recordMihomo(_ message: String, level: LogLevel, preferences: AdvancedSettings) {
        guard level.allowed(by: preferences.kernelLevel) else { return }
        let record = AppLogRecord(mihomo: message, level: level, date: .now, session: session)
        insert(record.entry(id: revision + 1, link: nil))
        if preferences.saveToDisk && preferences.saveKernelLogs { disk?.write(record, preferences: preferences) }
    }

    public func clear() {
        buffer = []
        head = 0
        changed()
    }

    // StaticString deliberately prevents interpolating URLs, server names or arbitrary failures.
    public func append(_ message: StaticString, _ category: LogCategory, source: LogSource = .app,
                       level: LogLevel = .info, operation: UUID? = nil, link: LogLink? = nil,
                       detail: MockLogDetail? = nil, date: Date = .now, report: StaticString? = nil,
                       code: StaticString? = nil, state: DiagnosticState? = nil,
                       trace: RuntimeTrace? = nil, preferences: AdvancedSettings) {
        guard level.allowed(by: source == .core ? preferences.kernelLevel : preferences.appLevel) else { return }
        let suffix = code.map { " · " + $0.description } ?? ""
        let label = Bundle.main.localizedLabel(message.description, table: "Logs") + suffix
        insert(LogEvent(id: revision + 1, date: date, source: source, level: level, category: category,
                        message: label, operation: operation, link: link, detail: detail, reportLabel: report.map { $0.description + suffix },
                        reportState: state, steps: trace?.steps ?? []))
    }

    private func insert(_ event: LogEvent) {
        if buffer.count < capacity {
            buffer.append(event)
        } else {
            buffer[head] = event
            head = (head + 1) % capacity
        }
        changed()
    }
}

public struct LogGroup: Identifiable, Sendable {
    public let first: LogEvent
    public fileprivate(set) var repeats: [LogEvent] = []
    public var id: Int { first.id }
    fileprivate var lastID: Int { repeats.last?.id ?? id }
    public var all: [LogEvent] { [first] + repeats }
}

public struct LogFilter: Equatable, Sendable {
    public enum Period: String, CaseIterable, Sendable {
        case session = "本次会话", five = "最近 5 分钟", half = "最近 30 分钟", hour = "最近 1 小时", custom = "自定义"
    }
    public var source: LogSource?
    public var level: LogLevel?
    public var category: LogCategory?
    public var operation: UUID?
    public var session: UUID?
    public var resource: UUID?
    public var query = ""
    public var exceptions = false
    public var hideConnections = false
    public var collapse = true
    public var period = Period.session
    public var start = Date.now.addingTimeInterval(-3600)
    public var end = Date.now
    public init() {}

    public func includes(_ date: Date, now: Date) -> Bool {
        switch period {
        case .session: true
        case .five: date >= now.addingTimeInterval(-300)
        case .half: date >= now.addingTimeInterval(-1800)
        case .hour: date >= now.addingTimeInterval(-3600)
        case .custom: date >= start && date <= end
        }
    }

    public func rows(_ events: [LogEvent], now: Date = .now) -> [LogGroup] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = [LogGroup]()
        var previous: LogEvent?
        for e in events {
            if Task.isCancelled { break }
            defer { previous = e }
            guard includes(e.date, now: now),
                  source == nil || source == e.source, level == nil || level == e.level,
                  category == nil || category == e.category, operation == nil || operation == e.operation,
                  session == nil || session == e.session, resource == nil || resource == e.resource,
                  !exceptions || e.level.rawValue >= LogLevel.warning.rawValue,
                  !hideConnections || e.category != .connection else { continue }
            if !term.isEmpty {
                let fields = [e.message, e.source.rawValue, e.level.title, e.category.rawValue] + (e.detail?.fields ?? [])
                guard fields.contains(where: { $0.localizedCaseInsensitiveContains(term) }) else { continue }
            }
            if collapse, let previous, previous.repeats(e),
               rows.last?.lastID == previous.id {
                rows[rows.count - 1].repeats.append(e)
            } else { rows.append(LogGroup(first: e)) }
        }
        return rows
    }
}

/// Filtered window. Only the two boundary groups can change when the journal rolls.
public struct LogPage: Sendable {
    public private(set) var rows = [LogGroup]()
    public private(set) var total = 0
    public private(set) var warnings = 0
    public private(set) var errors = 0
    public init() {}

    private mutating func count(_ event: LogEvent, _ delta: Int) {
        total += delta
        if event.level == .warning { warnings += delta }
        if event.level.rawValue >= LogLevel.error.rawValue { errors += delta }
    }

    public mutating func trim(before oldest: Int) {
        var removed = 0
        while removed < rows.count, rows[removed].id < oldest {
            let group = rows[removed]
            if group.lastID >= oldest {
                let keep = group.repeats.drop { $0.id < oldest }
                count(group.first, keep.count - group.repeats.count - 1)
                rows[removed] = LogGroup(first: keep.first!, repeats: Array(keep.dropFirst()))
                break
            }
            count(group.first, -1 - group.repeats.count)
            removed += 1
        }
        if removed > 0 { rows.removeFirst(removed) }
    }

    public mutating func append(_ groups: [LogGroup], collapse: Bool) {
        for group in groups { count(group.first, 1 + group.repeats.count) }
        if collapse, let first = groups.first, rows.last?.lastID == first.id - 1,
           rows.last?.first.repeats(first.first) == true {
            rows[rows.count - 1].repeats.append(first.first)
            rows[rows.count - 1].repeats.append(contentsOf: first.repeats)
            rows.append(contentsOf: groups.dropFirst())
        } else {
            rows.append(contentsOf: groups)
        }
    }
}
