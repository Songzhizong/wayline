import Foundation

/// IDs come from the configuration adapter. Display names may repeat across sources.
public enum ProxyMember: Identifiable, Equatable, Sendable {
    case node(ProxyNode)
    case group(id: String, name: String)
    case direct, reject

    public var id: String {
        switch self {
        case .node(let node): node.id
        case .group(let id, _): "group:" + id
        case .direct: "builtin:DIRECT"
        case .reject: "builtin:REJECT"
        }
    }

    public var node: ProxyNode? {
        if case .node(let value) = self { return value }
        return nil
    }

    public var name: String {
        switch self {
        case .node(let node): node.name
        case .group(_, let name): name
        case .direct: String(localized: "↗ 直连", table: "Proxies")
        case .reject: String(localized: "拒绝连接", table: "Proxies")
        }
    }

    package var configurationName: String {
        switch self {
        case .direct: "DIRECT"
        case .reject: "REJECT"
        default: name
        }
    }

    public var kind: String {
        switch self {
        case .node(let node): node.transport
        case .group: "策略组"
        case .direct: "DIRECT"
        case .reject: "REJECT"
        }
    }
}

public final class ProxyGroup: Identifiable, Sendable {
    public enum Mode: String, Sendable {
        case select = "手动选择", automatic = "自动选择", fallback = "故障转移", balance = "负载均衡"

        public var adapterType: String {
            switch self {
            case .select: "Selector"
            case .automatic: "URLTest"
            case .fallback: "Fallback"
            case .balance: "LoadBalance"
            }
        }

        package init?(mihomoType: String) {
            switch mihomoType {
            case "select": self = .select
            case "url-test": self = .automatic
            case "fallback": self = .fallback
            case "load-balance": self = .balance
            default: return nil
            }
        }
    }
    public let id: String
    public let name: String
    public let mode: Mode
    public let members: [ProxyMember]
    /// Presentation order is independent of fallback and compiler priority.
    public let displayMembers: [ProxyMember]
    public let nodeCount: Int
    public let sources: [String]
    public let transports: [String]
    private let memberIndices: [String: Int]
    public let addedIDs: Set<String>
    public let duplicateNames: Set<String>
    public let currentID: String?
    public let pendingProviders: Bool
    public let providerFailure: Bool
    public let liveSelection: Bool
    /// A native selector can only address the first occurrence of a name.
    public let shadowedIDs: Set<String>

    public init(id: String, name: String, mode: Mode = .select, members: [ProxyMember], currentID: String?,
                pendingProviders: Bool = false, providerFailure: Bool = false, liveSelection: Bool = false,
                shadowedIDs: Set<String> = [], addedIDs: Set<String> = []) {
        self.addedIDs = addedIDs
        self.pendingProviders = pendingProviders
        self.providerFailure = providerFailure
        self.liveSelection = liveSelection
        self.shadowedIDs = shadowedIDs
        self.id = id
        self.name = name
        self.mode = mode
        self.members = members
        self.currentID = currentID
        var names = Set<String>()
        var duplicates = Set<String>()
        var indices = [String: Int]()
        var sources = Set<String>(), transports = Set<String>()
        var nodeCount = 0
        for (index, member) in members.enumerated() {
            if !names.insert(member.name).inserted { duplicates.insert(member.name) }
            if indices[member.id] == nil { indices[member.id] = index }
            if let node = member.node {
                nodeCount += 1
                sources.insert(node.source)
                transports.insert(node.transport)
            }
        }
        duplicateNames = duplicates
        memberIndices = indices
        self.nodeCount = nodeCount
        self.sources = sources.sorted()
        self.transports = transports.sorted()
        displayMembers = liveSelection || addedIDs.isEmpty ? members :
            members.filter { addedIDs.contains($0.id) } + members.filter { !addedIDs.contains($0.id) }
    }

    public func member(id: String) -> ProxyMember? {
        if let index = memberIndices[id] { return members[index] }
        // Older choices and recent history only carried the pool/name digest.
        guard id.hasPrefix("wl_pick_"), id.utf8.count == 72 else { return nil }
        return members.first { $0.id.hasPrefix(id + ".") }
    }

    public func displayName(_ member: ProxyMember) -> String {
        guard duplicateNames.contains(member.name) else { return member.name }
        return member.name + " · " + (member.node?.source ?? member.kind)
    }

    public func selection(preferred: String?) -> ProxyMember? {
        guard mode != .balance else { return nil }
        if mode == .select, let preferred, let match = member(id: preferred) {
            return match
        }
        return currentID.flatMap(member(id:))
    }
}

public struct MemberFilter: Equatable, Sendable {
    public enum Order: String, CaseIterable, Sendable {
        case original = "默认排序", name = "名称", latency = "延迟从低到高"
    }
    public var query = ""
    public var source: String?
    public var transport: String?
    public var order = Order.original
    public init() {}

    /// Keep the runtime order (especially fallback priority) independent of the default display order.
    public func apply(to group: ProxyGroup, delays: [String: Int]) -> [ProxyMember] {
        apply(to: order == .original ? group.displayMembers : group.members, delays: delays)
    }

    public func apply(to members: [ProxyMember], delays: [String: Int]) -> [ProxyMember] {
        apply(to: members, delays: delays, checkCancellation: {})
    }

    public func apply(to members: [ProxyMember], delays: [String: Int],
                      checkCancellation: () throws -> Void) rethrows -> [ProxyMember] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let matches = words.isEmpty && source == nil && transport == nil ? members : try members.filter { member in
            try checkCancellation()
            if let source, member.node?.source != source { return false }
            if let transport, member.node?.transport != transport { return false }
            return words.allSatisfy { word in
                member.name.localizedCaseInsensitiveContains(word) || member.kind.localizedCaseInsensitiveContains(word) ||
                    member.node?.region.localizedCaseInsensitiveContains(word) == true ||
                    member.node?.source.localizedCaseInsensitiveContains(word) == true
            }
        }
        switch order {
        case .original: return matches
        case .name:
            return try matches.sorted {
                try checkCancellation()
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        case .latency:
            return try matches.sorted {
                try checkCancellation()
                return (delays[$0.id] ?? .max) < (delays[$1.id] ?? .max)
            }
        }
    }
}
