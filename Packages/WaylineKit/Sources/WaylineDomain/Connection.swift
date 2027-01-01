import Foundation

/// Evidence is captured once, not looked up again when the selection changes.
public struct Connection: Identifiable, Sendable {
    public enum Result: String, CaseIterable, Sendable {
        case proxy = "代理", direct = "直连", reject = "拒绝", unknown = "未知"
    }
    public enum Origin: String, CaseIterable, Sendable {
        case personal = "分流规则", preference = "TUN 直连偏好", configuration = "配置规则"
        case fallback = "默认兜底", mode = "代理模式", kernel = "内核内部", unknown = "未知"
    }
    public struct Exit: Equatable, Sendable {
        public let identity: String?
        public let result: Result
        public let name: String
        public let groupID: String?
        public let group: String?
        public let hops: [String]
        /// Captured with the exit, independently of the destination and later policy selections.
        public let region: ServerRegion?
        public init(_ result: Result, _ name: String, groupID: String? = nil, group: String? = nil,
                    hops: [String] = [], region: ServerRegion? = nil, identity: String? = nil) {
            self.identity = identity
            self.result = result
            self.name = name
            self.groupID = groupID
            self.group = group
            self.hops = hops
            if result == .proxy {
                let resolved = region ?? ServerRegion.identify(name: name)
                self.region = resolved == .unknown ? nil : resolved
            } else {
                self.region = nil
            }
        }
        public static let direct = Self(.direct, "DIRECT")
        public static let reject = Self(.reject, "REJECT")
        public static let unknown = Self(.unknown, "未知")
    }
    /// More than one compiled path can dial the same endpoint through the same relay.
    public struct RelayPath: Sendable, Equatable {
        public let chain: String?
        public let finalNode: String?
        public let region: ServerRegion?
        public init(chain: String?, finalNode: String?, region: ServerRegion? = nil) {
            self.chain = chain
            self.finalNode = finalNode
            let resolved = region ?? finalNode.map { ServerRegion.identify(name: $0) }
            self.region = resolved == .unknown ? nil : resolved
        }
    }
    public struct Source: Sendable {
        public enum Kind: Sendable { case local, lan, core, unknown }
        // Disjoint from a bundle identifier or an absolute executable path.
        public static let lanPrefix = "lan:"
        public var lanKey: String? { kind == .lan ? ip.map { Self.lanPrefix + $0 } : nil }
        public static func lanIP(for key: String) -> String? {
            key.hasPrefix(lanPrefix) ? String(key.dropFirst(lanPrefix.count)) : nil
        }

        public let kind: Kind
        public let ip: String?
        public let port: Int?
        public let inboundPort: Int?

        public init(_ kind: Kind, ip: String? = nil, port: Int? = nil, inboundPort: Int? = nil) {
            self.kind = kind
            self.ip = ip
            self.port = port
            self.inboundPort = inboundPort
        }
    }

    public struct Process: Sendable, Equatable {
        public enum Evidence: String, Sendable {
            case kernel = "内核上报"
            case disabled = "进程查找已关闭", onDemand = "按需查找，内核未返回进程"
            case missing = "内核未返回进程，无法确认本机归属"
        }
        public let evidence: Evidence?
        public let isCore: Bool
        public let app: String?
        public let bundleID: String?
        public let bundle: String?
        public let name: String?
        public let path: String?
        public let pid: Int?
        public init(app: String? = nil, bundleID: String? = nil, bundle: String? = nil,
                    name: String? = nil, path: String? = nil, pid: Int? = nil, isCore: Bool = false,
                    evidence: Evidence? = nil) {
            self.evidence = evidence
            self.isCore = isCore
            self.app = app
            self.bundleID = bundleID
            self.bundle = bundle
            self.name = name
            self.path = path
            self.pid = pid
        }
        public var label: String { isCore ? String(localized: "Wayline 内核", table: "Connections") : app ?? name ?? String(localized: "未知进程", table: "Connections") }
        public var key: String { isCore ? "internal:core" : bundle ?? path ?? name ?? "未知进程" }
    }

    public let id: UUID
    public let session: Date
    public let started: Date
    public let source: Source

    /// Keep the original application keys for history and live-to-history navigation.
    public var trafficSourceKey: String? {
        source.kind == .lan ? source.lanKey : process.bundleID ?? process.path
    }
    public let process: Process
    public let host: String?
    public let ip: String?
    public let port: Int
    public let transport: String
    public let inbound: String
    public let capture: String
    public let domainSource: String?
    public let origin: Origin
    public let rule: String
    public let ruleID: UUID?
    public let ruleDetail: String
    public var isInternal: Bool { process.isCore }
    public let relayPaths: [RelayPath]
    public let exit: Exit
    public let revision: UUID
    public let profile: String
    /// Identities in the installed document, including aliases of the outermost adapter.
    public var outletIDs = [String]()
    public var protection = false
    public var candidateRuleIDs = Set<UUID>()
    public var sniffHost: String?
    public var candidates = [String]()
    public var interface: String?
    public var publicIP: String?
    public var ended: Date?
    public var failure: String?
    public var up = 0, down = 0, uploaded = 0, downloaded = 0
    public var hostName: String { host ?? ip ?? String(localized: "未知") }
    public var target: String { (hostName.contains(":") ? "[\(hostName)]" : hostName) + ":\(port)" }
    public var status: String { failure != nil ? String(localized: "失败") : ended != nil ? String(localized: "已结束", table: "Connections") : String(localized: "已连接") }

    public init(id: UUID = UUID(), session: Date, started: Date, process: Process, host: String?, ip: String?, port: Int,
                transport: String, inbound: String, capture: String, domainSource: String?,
                origin: Origin, rule: String, ruleID: UUID? = nil, ruleDetail: String = "",
                exit: Exit, revision: UUID, profile: String, relayPaths: [RelayPath] = [], source: Source = .init(.unknown)) {
        self.id = id
        self.session = session
        self.started = started
        self.source = process.isCore ? .init(.core) : source
        self.process = process
        self.host = host
        self.ip = ip
        self.port = port
        self.transport = transport
        self.inbound = inbound
        self.capture = capture
        self.domainSource = domainSource
        self.origin = origin
        self.rule = rule
        self.ruleID = ruleID
        self.ruleDetail = ruleDetail
        self.relayPaths = relayPaths
        self.exit = exit
        self.revision = revision
        self.profile = profile
    }
}
