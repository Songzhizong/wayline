import Foundation

// Shared by resource lists, selectors, diagnostics and subscription metadata.
// Compile once, since every source rule passes through this check.
public enum SourcePrivacy {
    private static let credentials = try! NSRegularExpression(
        pattern: #"(?i)://|token=|password=|authorization:|bearer |-----begin |age-secret-key|cookie:|\p{Cc}|\p{Cf}"#
    )

    public static func sensitive(_ text: String) -> Bool {
        credentials.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }
}

public enum ResourceKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case nodes = "proxies", proxyProviders = "proxy-providers", groups = "proxy-groups", rules, ruleProviders = "rule-providers"
    public var isProvider: Bool { self == .proxyProviders || self == .ruleProviders }
    package var namespace: [Self] { isProvider ? [self] : [.nodes, .groups] }
    public var id: String { rawValue }
}

public enum ResourceOrigin: Sendable {
    case original, added, prepend, append, fallback, removed
    public var custom: Bool { self == .added || self == .prepend || self == .append }
}

public struct SourceRow: Sendable, Identifiable {
    public let id: Int
    public var origin: ResourceOrigin = .original
    // Index in its owning block. The row ID indexes the current merged list.
    public var offset = 0
    public var conflict = false
    public package(set) var ruleIssue: String?
    public package(set) var ruleSummary: (payload: String, target: String)?
    public package(set) var providerIssue: String?
    public package(set) var providerWarning: String?
    public package(set) var payloadCount = 0
    package var payloadDialers = Set<String>()
    package var eligiblePayloadCount = 0
    public package(set) var providerUseCount = 0
    public package(set) var dynamicUseCount = 0
    public package(set) var groupIssue: String?
    public func key(_ kind: ResourceKind) -> String {
        switch kind {
        case .rules: yaml
        case .ruleProviders, .proxyProviders: values["provider"] ?? ""
        default: values["name"] ?? ""
        }
    }
    public package(set) var title: String
    public let type, detail: String
    public func displayType(_ kind: ResourceKind) -> String {
        switch kind {
        case .nodes: NodeSettings.protocols.contains(type) ? type : String(localized: "未知")
        case .groups: GroupSettings.types.contains(type) || type == "relay" ? type : String(localized: "未知")
        default: type == "未知" ? String(localized: "未知") : type
        }
    }
    public let values: [String: String]
    public let yaml: String
    public init(id: Int, title: String, type: String, detail: String, values: [String: String], yaml: String) {
        self.id = id
        self.title = title
        self.type = type
        self.detail = detail
        self.values = values
        self.yaml = yaml
    }
}

public struct SourceUse: Sendable {
    public let owner: ResourceKind?
    public let index: Int?
    // Large subscriptions have thousands of references. Format a rule's location
    // only when a diagnostic or detail view actually displays it.
    private enum Location: Sendable {
        case text(String)
        case rule(Int, line: Int?)
    }
    private let sourceLocation: Location
    public var location: String {
        switch sourceLocation {
        case .text(let text): return text
        case .rule(let index, let line):
            let label = String(localized: "规则 #\(index + 1)", table: "Subscriptions")
            guard let line else { return label }
            return String(localized: "\(label) · 第 \(line) 行", table: "Subscriptions")
        }
    }
    public enum Requirement: Sendable { case domain, ip, route }
    package var providerDownload = false
    package var ruleReference = false
    package var inactive = false
    public package(set) var requirement: Requirement?

    public init(owner: ResourceKind?, index: Int?, location: String) {
        self.owner = owner
        self.index = index
        sourceLocation = .text(location)
    }

    package init(rule index: Int, line: Int?) {
        owner = .rules
        self.index = index
        sourceLocation = .rule(index, line: line)
    }
}

public struct SourceDocument: Sendable {
    public let id, version: UUID
    // text/preview always belong to the original editor. Rows and references reflect the merge.
    public var text, preview: String
    // A browsing snapshot has its own row indices. Never use it to address merged edits.
    public package(set) var isOriginalSnapshot = false
    package var originalCounts: [ResourceKind: Int] = [:]
    package var originalExternalProviders: Set<ResourceKind>?
    package var externalProviders: Set<ResourceKind> {
        originalExternalProviders ?? Set([ResourceKind.proxyProviders, .ruleProviders].filter { kind in
            self[kind].contains { $0.type == "http" || $0.type == "file" }
        })
    }
    // Only the repository may grant access. Never populated by subscription YAML.
    package var providerDirectory: String?
    package var providerRefresh: Date?
    public var local = false
    public var links = ConfigurationLinks()
    public var enabled = true
    public package(set) var damagedOverrides = false
    package enum Fault: Hashable {
        case suspendedReference(ResourceKind, Int, String)
        case duplicate(String), reference(String, String), group(String, String), provider(String, String)
        case proxyProvider(String, String), rule(String, String), subrules(String), collision(ResourceKind, String)
    }
    package var errors = Set<Fault>()
    package var hiddenNames = Set<String>()
    package var parsedRules = [ParsedRule]()
    package var subRules = [String: [ParsedRule]]()
    public var mergeFailed = false
    public var addedCount = 0
    public var removed: [ResourceKind: [SourceRow]] = [:]
    public var removedCount: Int { removed.values.reduce(0) { $0 + $1.count } }
    public var conflicts: [ResourceKind: [SourceRow]] = [:]
    public var notices: [String] = []
    public package(set) var conflictNotice: Int?
    public package(set) var ruleNotices = [Int:Int]()
    public package(set) var groupNotices = [Int:Int]()
    public var overrideYAML = ""
    // Keep the editable snapshot available for repair. Never export ambiguous routes.
    package var workingText = ""
    package var cycles = Set<[String]>()
    public package(set) var providerNotices = [Int:Int]()
    package var missingProviderUses = [String:[SourceUse]]()
    package var providerErrors = [String]()
    public package(set) var subRuleNames = [String]()
    package var ruleErrors = [String]()
    public var mergeBlocked: Bool { !errors.isEmpty || mergeFailed || !cycles.isEmpty || !conflicts.isEmpty }
    public var mergedText: String {
        get { mergeBlocked ? "" : workingText }
        set { workingText = newValue }
    }
    public var mergedPreview = ""
    public var overrideDigest: Data?
    public var revision = 0
    public var resources: [ResourceKind: [SourceRow]]
    package var references: [ResourceKind: [Int: [SourceUse]]]
    public var proxyProviderNames: [String] { self[.proxyProviders].map { $0.key(.proxyProviders) } }
    public package(set) var proxyProviderNotices = [Int:Int]()
    public let hasDNS, hasTUN: Bool
    // Only used when compiling original nodes from this specific subscription.
    package var nodeDNSPolicies = [String: [String]]()

    public init(id: UUID, version: UUID, text: String, preview: String, resources: [ResourceKind: [SourceRow]],
                hasDNS: Bool, hasTUN: Bool, references: [ResourceKind: [Int: [SourceUse]]] = [:]) {
        self.id = id
        self.version = version
        self.text = text
        self.preview = preview
        self.workingText = text
        self.mergedPreview = preview
        self.resources = resources
        self.hasDNS = hasDNS
        self.hasTUN = hasTUN
        self.references = references
    }

    // Keep user references with the suspended addition, even when the upstream
    // definition is a group and the local definition is a node (or vice versa).
    package mutating func separateConflictingReferences() {
        for (kind, rows) in conflicts {
            let suspended = Dictionary(rows.map { ($0.key(kind), $0.id) }, uniquingKeysWith: { first, _ in first })
            for target in kind.namespace {
                for original in self[target] {
                    guard let id = suspended[original.key(target)],
                          let uses = references[target]?[original.id] else { continue }
                    var custom = [SourceUse](), upstream = [SourceUse]()
                    for use in uses {
                        if let owner = use.owner, let index = use.index, index >= 0, self[owner][index].origin.custom {
                            custom.append(use)
                        } else { upstream.append(use) }
                    }
                    references[target]?[original.id] = upstream
                    references[kind, default: [:]][id, default: []].append(contentsOf: custom)
                }
            }
        }
    }

    public func hidesName(_ name: String) -> Bool {
        hiddenNames.contains(name) || SourcePrivacy.sensitive(name)
    }

    public func dialerChoices(excluding index: Int?, name: String?, query: String) -> [ResourceKind: [SourceRow]] {
        let ambiguous = Set([ResourceKind.nodes, .groups].flatMap { kind in
            (conflicts[kind] ?? []).map { $0.key(kind) }
        })
        var choices = [ResourceKind: [SourceRow]]()
        for kind in [ResourceKind.groups, .nodes] {
            choices[kind] = self[kind].filter { row in
                (kind != .nodes || row.id != index) && row.title != "••••" && row.title != name &&
                    !ambiguous.contains(row.title) && (query.isEmpty || row.title.localizedCaseInsensitiveContains(query))
            }
        }
        return choices
    }

    public func hasOriginalReference(to kind: ResourceKind, index: Int) -> Bool {
        (references[kind]?[index] ?? []).contains { use in
            if use.inactive { return false }
            guard let owner = use.owner, let i = use.index else { return true }
            return i >= 0 && !self[owner][i].origin.custom
        }
    }

    public func usages(of kind: ResourceKind, indices: Set<Int>, deleting: Bool = false) -> [String] {
        var locations = Set<String>()
        return indices.sorted().flatMap { references[kind]?[$0] ?? [] }.compactMap { use in
            if use.inactive { return nil }
            if deleting, use.owner == kind, let i = use.index, indices.contains(i) { return nil }
            let location = use.location
            return locations.insert(location).inserted ? location : nil
        }
    }

    public subscript(kind: ResourceKind) -> [SourceRow] { resources[kind] ?? [] }
}

public enum SourceChange: Sendable {
    case raw(String)
    case links(ConfigurationLinks)
    case localRule(Int?, String, ConfigurationLinks)
    case localGroup(Int?, String, MemberSettings)
    case fields(ResourceKind, Int?, [String: String])
    case fragment(ResourceKind, Int?, String)
    case delete(ResourceKind, Set<Int>)
    case moveRule(Int, Int)
    case rule(Int?, String, append: Bool)
    case restore(ResourceKind, Set<Int>)
    case enable(Bool)
    case clear
}

public enum SourceIssue: Error, Sendable, Equatable {
    case stale, invalid(String), syntax(Int, Int)
    public var message: String {
        switch self {
        case .stale: String(localized: "来源正在更新或版本已变化，请重新打开配置。", table: "Subscriptions")
        case .invalid(let message): message
        case .syntax(let line, let column): String(localized: "YAML 语法错误，位于第 \(line) 行、第 \(column) 列。", table: "Subscriptions")
        }
    }
}
