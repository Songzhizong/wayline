import Foundation

public struct Subscription: Identifiable, Codable, Equatable, Sendable {
    public enum Artwork: Codable, Equatable, Sendable { case wave, mountain, leaf, link, file }
    public struct Usage: Codable, Equatable, Sendable {
        public let used: Double
        public let total: Double
        public var remaining: Double? {
            guard total.isFinite, total > 0, used.isFinite, used >= 0 else { return nil }
            return max(0, total - used)
        }
        public init(_ used: Double, of total: Double) {
            self.used = used
            self.total = total
        }
    }
    public struct Update: Identifiable, Codable, Equatable, Sendable {
        public enum Result: Codable, Sendable, Equatable {
            case downloaded(Int), unchanged, timeout, failed(Failure)

            public var problem: String? {
                switch self {
                case .timeout: String(localized: "连接超时")
                case .failed(let reason): reason.message
                default: nil
                }
            }
        }
        public private(set) var id = UUID()
        public let date: Date
        public let automatic: Bool
        public let result: Result
        public let sizeKB: Int?

        public init(_ date: Date, automatic: Bool, result: Result, previousSize: Int? = nil) {
            self.date = date
            self.automatic = automatic
            self.result = result
            if case .downloaded(let size) = result { sizeKB = size }
            else { sizeKB = result == .unchanged ? previousSize : nil }
        }
    }

    public private(set) var id = UUID()
    public var name: String
    public var host: String
    public var addressRevision: UUID?
    public let artwork: Artwork
    // An app-created document has no original file.
    public var createdLocally: Bool?
    public var localFilename: String?
    public var isLocal: Bool { localFilename != nil || createdLocally == true }

    public init(localFile: URL) {
        self.init(name: localFile.deletingPathExtension().lastPathComponent,
                  host: "", artwork: .file, automatic: false)
        localFilename = localFile.lastPathComponent
    }

    public var usage: Usage?
    public var expiry: String? // Legacy display value and mock data.
    public var expiresAt: Date?
    public var targetKindChanged: Bool?
    public var automatic: Bool
    public var hours: Int
    public var history: [Update]
    public var editedSizeKB: Int?
    public var cachedSizeKB: Int?
    public var sizeKB: Int? { editedSizeKB ?? cachedSizeKB ?? history.lazy.compactMap(\.sizeKB).first }

    public mutating func limitHistory() {
        guard history.count > 100 else { return }
        cachedSizeKB = sizeKB
        history.removeLast(history.count - 100)
    }
    // Existing records have no pending name and retain their current title.
    public var awaitingTitle: Bool?
    public var cacheID: UUID?
    public var failed: Bool { history.first?.result.problem != nil }
    public var nextUpdate: Date? {
        guard !isLocal, automatic, let last = history.first else { return nil }
        return last.date.addingTimeInterval(Double(hours) * 3600)
    }

    public init(name: String, host: String, artwork: Artwork = .link,
                usage: Usage? = nil, expiry: String? = nil, automatic: Bool = true,
                hours: Int = 12, history: [Update] = []) {
        self.name = name
        self.host = host
        self.artwork = artwork
        self.usage = usage
        self.expiry = expiry
        self.automatic = automatic
        self.hours = hours
        self.history = history
    }
}

extension Subscription {
    public enum Failure: Error, Codable, Equatable, Sendable {
        case http(Int), network, fileRead, invalid, tooLarge, credentials, storage, insecureRedirect

        public var message: String {
            switch self {
            case .http(let status): String(localized: "服务器返回 HTTP \(status)", table: "Subscriptions")
            case .network: String(localized: "无法连接订阅服务器，请检查网络与证书", table: "Subscriptions")
            case .fileRead: String(localized: "无法读取文件，请选择可访问的 .yaml 或 .yml 文件", table: "Subscriptions")
            case .invalid: String(localized: "未找到有效的 Clash / Mihomo YAML 配置", table: "Subscriptions")
            case .tooLarge: String(localized: "配置文件超过 10 MB", table: "Subscriptions")
            case .credentials: String(localized: "无法读取配置来源信息，请检查文件权限", table: "Subscriptions")
            case .storage: String(localized: "无法保存配置来源，请检查目录权限和可用空间", table: "Subscriptions")
            case .insecureRedirect: String(localized: "已阻止不安全的重定向", table: "Subscriptions")
            }
        }
    }
}
