import CryptoKit
import Foundation
import WaylineRuntimeAPI
import WaylineApplication
import WaylineDomain

/// Names are derived from identity, never from the selected profile or list position.
struct RuntimeNames: Sendable {
    private(set) var forward = [String: String]()
    private(set) var reverse = [String: [String]]()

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
                case .proxyProviders: prefix = "pp"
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
