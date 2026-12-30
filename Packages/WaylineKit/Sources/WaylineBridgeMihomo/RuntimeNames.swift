import CryptoKit
import Foundation
import WaylineRuntimeAPI
import WaylineApplication
import WaylineDomain

/// Names are derived from identity, never from the selected profile or list position.
struct RuntimeNames: Sendable {
    private(set) var forward = [String: String]()
    private(set) var reverse = [String: [String]]()

    // Join source to CompilationRevision.sources, never to the currently
    // selected document. Keep display names separate from these identities.
    struct PoolOrigin: Sendable, Equatable {
        let source: UUID
        let pool, group, originalDigest: String
        // Digest of a later segment's input name. Keep the first occurrence
        // independent of prefix/suffix edits, segment order and list position.
        let variant: String?
    }
    var removedChoices = [String: String]()
    var nativeGroups = Set<String>()
    var poolTitles = [String: String]()
    var providerTitles = [String: String]()
    private(set) var poolMembers = [String: PoolOrigin]()

    mutating func registerMember(_ origin: PoolOrigin) throws -> String {
        let suffix = origin.variant.map { ":repeat:" + $0 } ?? ""
        let id = origin.pool + ":member:" + origin.originalDigest + suffix + ":group:" + origin.group
        let name = try register(id, prefix: "n")
        poolMembers[name] = origin
        return name
    }

    // Internal candidates share their public chain identity in diagnostics.
    // They are never individually addressable as rule or DNS targets.
    struct Chain: Sendable, Equatable {
        struct Path: Sendable, Equatable {
            let relay, name: String
        }
        let mode: PersonalLibrary.Chain.Mode
        var paths = [Path]()
    }
    var chains = [String: Chain]()

    mutating func registerPath(chain: String, relay: String) throws -> String {
        let id = chain + ":via:" + relay
        let name = try register(id, prefix: "c")
        forward[id] = nil
        reverse[name] = [chain]
        return name
    }

    // Keep reverse attribution, but never grant a new DNS or measurement
    // target solely because native health checks require it.
    mutating func hideHealthDependencies(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for id in ids { forward[id] = nil }
        for (name, origin) in poolMembers where ids.contains(origin.group) {
            for id in reverse[name] ?? [] { forward[id] = nil }
        }
    }

    mutating func removeProxy(_ id: String) {
        if let name = forward.removeValue(forKey: id) { reverse[name] = nil }
    }

    // A rule can require a proxy while another rule targets the same
    // subscription group with its original semantics.
    private static let requiredPrefix = "wl_required_"

    static func outlet(in chain: [String]) -> String? {
        chain.last { !$0.hasPrefix(requiredPrefix) }
    }

    func route(_ id: String, requireProxy: Bool) throws -> String {
        let name = try resolve(id)
        return requireProxy && id.hasPrefix("group:") && !id.hasPrefix("group:personal:") ? Self.requiredPrefix + name : name
    }

    func resolve(_ id: String) throws -> String {
        guard let name = forward[id] else {
            throw CompilationDiagnostic("missing_reference", String(localized: "引用的运行资源不存在。", table: "Runtime"), resource: id)
        }
        return name
    }

    @discardableResult
    mutating func register(_ id: String, prefix: String, scope: String = "") throws -> String {
        let hash = SHA256.hash(data: Data((scope + id).utf8))
        let name = "wl_" + prefix + "_" + hash.prefix(16).map { String(format: "%02x", $0) }.joined()
        guard forward[id] == nil, reverse[name] == nil else {
            throw CompilationDiagnostic("duplicate_identity", String(localized: "存在重复的运行资源身份。", table: "Runtime"), resource: id)
        }
        forward[id] = name
        reverse[name] = [id]
        return name
    }

    init(_ input: RuntimeConfiguration, kinds: [String: ResourceKind]) throws {
        let plan = input.configuration
        removedChoices = plan.removedChoices
        for name in RuleChoices.builtins {
            let id = "builtin:" + name
            forward[id] = name
            reverse[name] = [id]
        }
        if let rules = plan.rules {
            for key in rules.subrules.keys.sorted() {
                try register("sub:" + key, prefix: "sr", scope: rules.source.uuidString)
            }
        }
        let library = input.library
        let servers = Set(library.servers.map { PersonalLibrary.key($0.id) })
        let chains = Set(library.chains.map { PersonalLibrary.key($0.id) })
        let links = Set(library.links.map { PersonalLibrary.key($0.id) })
        for id in plan.dependencies.keys.sorted() {
            let prefix: String
            if links.contains(id) { continue }
            if plan.members[id] != nil { prefix = "g" }
            else if servers.contains(id) { prefix = "p" }
            else if chains.contains(id) { prefix = "c" }
            else {
                switch kinds[id] {
                case .nodes: prefix = "n"
                case .proxyProviders: continue // Registered per group and provider.
                case .ruleProviders: prefix = "rp"
                default: throw CompilationDiagnostic("missing_definition", String(localized: "缺少有效资源定义。", table: "Runtime"), resource: id)
                }
            }
            try register(id, prefix: prefix)
        }
        // Preserve the original node as the first identity, followed by personal aliases.
        for id in links.sorted() {
            guard let targets = plan.dependencies[id] else { continue }
            guard targets.count == 1, let target = targets.first, kinds[target] == .nodes else {
                throw CompilationDiagnostic("invalid_link", String(localized: "个人节点引用已失效。", table: "Runtime"), resource: id)
            }
            let name = try resolve(target)
            forward[id] = name
            reverse[name, default: []].append(id)
        }
    }
}
