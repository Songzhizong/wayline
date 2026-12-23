import CryptoKit
import Foundation
import WaylineDomain
import Yams

public struct PersonalFiles: Sendable {
    private let url: URL
    public init(directory: URL) {
        url = directory.appending(path: "personal.json")
    }

    private func read() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    public func load() throws -> (PersonalLibrary, Data?) {
        guard let data = try read() else { return (PersonalLibrary(), nil) }
        let result = try JSONDecoder().decode(PersonalLibrary.self, from: data)
        guard result.version == 1 else { throw SourceIssue.stale }
        try result.validateRuleReferences()
        return (result, Data(SHA256.hash(data: data)))
    }

    public func save(_ library: PersonalLibrary, expected: Data?) throws -> Data {
        guard library.version == 1 else { throw SourceIssue.stale }
        try library.validateRuleReferences()
        return try withWriter { try saveLocked(library, expected: expected) }
    }

    func withWriter<T>(_ body: () throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        try PrivateFiles.directory(directory)
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SourceIssue.stale }
        defer { close(fd) }
        return try body()
    }

    func saveLocked(_ library: PersonalLibrary, expected: Data?) throws -> Data {
        let existing = try read()
        guard existing.map({ Data(SHA256.hash(data: $0)) }) == expected else { throw SourceIssue.stale }
        let data = try JSONEncoder().encode(library)
        try PrivateFiles.write(data, to: url)
        return Data(SHA256.hash(data: data))
    }
}

public enum PersonalEditor {
    public static func draft(_ kind: ResourceKind, yaml: String, fields: [String:String]) throws -> SourceRow {
        try SourceYAML.draft(kind, yaml: yaml, fields: fields)
    }

    // A name-only symbol lets the existing picker and reference index see a chain/link.
    // These symbols must never be handed to a runtime compiler as node definitions.
    private static func symbol(_ name: String) throws -> String {
        try SourceYAML.encoded(["name": Node(name, .implicit, .doubleQuoted), "type": "reference"])
    }

    private static func adapter(_ value: PersonalLibrary) throws -> SourceOverrides {
        let names = value.links.map(\.name) + value.chains.map(\.name)
        return try SourceOverrides(editableNodes: value.servers.map(\.yaml) + names.map(symbol), groups: value.groups.map(\.yaml))
    }

    public static func document(_ value: PersonalLibrary) throws -> SourceDocument {
        for entry in value.servers { try entry.preferences?.validate() }
        for link in value.links { try link.preferences?.validate() }
        let ids = value.outlets + value.groups.map(\.id)
        guard Set(ids).count == ids.count else { throw SourceIssue.stale }
        let empty = try SourceYAML.document("{}", id: value.revision, version: value.revision)
        let doc = try adapter(value).merge(empty)
        let rows = doc[.nodes] + doc[.groups]
        guard !doc.mergeBlocked, rows.count == ids.count,
              Set(rows.map(\.title)).count == ids.count,
              rows.allSatisfy({ GroupSettings.validName($0.title) && $0.title != "••••" &&
                  !SourcePrivacy.sensitive($0.title) && !SourceReferences.reserved.contains($0.title) }) else {
            throw SourceIssue.invalid(String(localized: "请检查名称、重复资源、失效引用或循环依赖。", table: "Proxies"))
        }
        let endpoints = Set(value.endpoints)
        for chain in value.chains {
            if let address = chain.testAddress, !ServiceTarget("测速", address).valid {
                throw SourceIssue.invalid(String(localized: "请填写有效的 HTTP 或 HTTPS 测速地址，不含账号、密码或片段。"))
            }
            let valid = chain.hops.allSatisfy { hop in
                switch hop {
                case .personal(let id): endpoints.contains(id)
                case .node(_, let name): GroupSettings.validName(name) && !SourcePrivacy.sensitive(name)
                }
            }
            guard valid, value.resolvedHop(chain.relay) != value.resolvedHop(chain.exit) else {
                throw SourceIssue.invalid(String(localized: "请为代理链选择两个不同且有效的服务器。", table: "Proxies"))
            }
        }
        return doc
    }

    public static func applying(_ change: PersonalLibrary.Change, to old: PersonalLibrary) throws -> PersonalLibrary {
        var value = old
        var edits = try adapter(old)
        let doc = try document(old)
        func checkDelete(_ index: Int, _ kind: ResourceKind) throws {
            if let usage = doc.usages(of: kind, indices: [index], deleting: true).first {
                throw SourceIssue.invalid(String(localized: "仍被引用，请先处理\(usage)。", table: "Proxies"))
            }
        }
        switch change {
        case .resource(let action, let sources, let preferences):
            guard case .fragment(let kind, let index, let yaml) = action,
                  kind == .nodes || kind == .groups else { throw SourceIssue.stale }
            let draft = try SourceYAML.draft(kind, yaml: yaml, fields: [:])
            if kind == .nodes {
                guard index.map(value.servers.indices.contains) ?? true else { throw SourceIssue.stale }
                guard draft.values["dialer-proxy", default: ""].isEmpty else {
                    throw SourceIssue.invalid(String(localized: "请通过「代理链」设置前置中转。", table: "Proxies"))
                }
                if index == nil { value.servers.append(.init(yaml: yaml)) }
                if let preferences { value.servers[index ?? (value.servers.count - 1)].preferences = preferences }
            } else {
                guard index.map(value.groups.indices.contains) ?? true else { throw SourceIssue.stale }
                if index == nil { value.groups.append(.init(yaml: yaml)) }
                let fields = draft.values
                let builtin = Set(GroupSettings.builtins).subtracting(["DIRECT", "REJECT"])
                guard !GroupSettings.includes("include-all-providers", fields), GroupSettings.list(fields["use"]).isEmpty,
                      builtin.isDisjoint(with: GroupSettings.list(fields["proxies"])) else {
                    throw SourceIssue.invalid(String(localized: "个人策略组支持服务器、代理链、直连和拒绝。", table: "Proxies"))
                }
                let position = index ?? value.groups.count - 1
                value.groups[position].memberSources = GroupSettings.includes("include-all-proxies", fields) ? sources : nil
                let nested = Set(doc[.groups].map(\.title))
                guard GroupSettings.list(draft.values["proxies"]).allSatisfy({ !nested.contains($0) }),
                      !nested.contains(draft.values["empty-fallback"] ?? "") else {
                    throw SourceIssue.invalid(String(localized: "个人策略组暂不支持嵌套其他组。", table: "Proxies"))
                }
            }
            try edits.apply(action, to: doc)
        case .link(let link):
            guard !value.links.contains(where: { $0.source == link.source && $0.original == link.original }) else {
                throw SourceIssue.invalid(String(localized: "已引用此节点。", table: "Proxies"))
            }
            value.links.append(link)
            edits = try adapter(value)
        case .rebind(let link):
            guard let i = value.links.firstIndex(where: { $0.id == link.id }), value.links[i].name == link.name else {
                throw SourceIssue.stale
            }
            guard !value.links.contains(where: { $0.id != link.id && $0.source == link.source && $0.original == link.original }) else {
                throw SourceIssue.invalid(String(localized: "该节点已被其他个人代理引用。", table: "Proxies"))
            }
            value.links[i] = link
        case .chain(let chain):
            if let index = value.chains.firstIndex(where: { $0.id == chain.id }) {
                let slot = value.endpoints.count + index
                if value.chains[index].name != chain.name {
                    try edits.apply(.fragment(.nodes, slot, symbol(chain.name)), to: doc)
                }
                value.chains[index] = chain
            } else {
                value.chains.append(chain)
                edits = try adapter(value)
            }
        case .remove(let id):
            guard !value.rules.contains(where: { $0.exit == .personal(id) }) else {
                throw SourceIssue.invalid(String(localized: "个人规则仍在使用此出口，请先更换规则出口或删除相关规则。", table: "Proxies"))
            }
            if let chain = value.chains.first(where: { $0.hops.contains(.personal(id)) }) {
                throw SourceIssue.invalid(String(localized: "代理链「\(chain.name)」仍在使用此服务器。", table: "Proxies"))
            }
            if let index = value.outlets.firstIndex(of: id) { try checkDelete(index, .nodes) }
            else if let index = value.groups.firstIndex(where: { $0.id == id }) { try checkDelete(index, .groups) }
            else { throw SourceIssue.stale }
            value.servers.removeAll { $0.id == id }
            value.links.removeAll { $0.id == id }
            value.chains.removeAll { $0.id == id }
            value.groups.removeAll { $0.id == id }
            edits = try adapter(value)
        }
        value.revision = UUID()
        let next = try edits.merge(SourceYAML.document("{}", id: value.revision, version: value.revision))
        guard !next.mergeBlocked, next[.nodes].count == value.outlets.count, next[.groups].count == value.groups.count else {
            throw SourceIssue.invalid(String(localized: "名称冲突或引用失效，请检查后重试。", table: "Proxies"))
        }
        // The form adapter appends after virtual aliases and chains. Only owned
        // records belong in servers; never persist an editor-only reference row.
        for i in value.servers.indices {
            let position = i < old.servers.count ? i : next[.nodes].count - 1
            let row = next[.nodes][position]
            guard NodeSettings(row.type).known else { throw SourceIssue.invalid(String(localized: "代理服务器协议无效。", table: "Proxies")) }
            value.servers[i].yaml = row.yaml
        }
        for i in value.groups.indices { value.groups[i].yaml = next[.groups][i].yaml }
        _ = try document(value)
        return value
    }
}
