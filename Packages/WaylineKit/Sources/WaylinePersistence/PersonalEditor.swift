import Foundation
import WaylineDomain
import Yams

public enum PersonalEditor {
    public static func draft(_ kind: ResourceKind, yaml: String, fields: [String:String]) throws -> SourceRow {
        try SourceYAML.draft(kind, yaml: yaml, fields: fields)
    }

    // A name-only symbol lets the existing picker and reference index see a chain/link.
    // These symbols must never be handed to a runtime compiler as node definitions.
    private static func symbol(_ name: String) throws -> String {
        try SourceYAML.encoded(["name": Node(name, .implicit, .doubleQuoted), "type": "reference"])
    }

    private static func adapter(_ value: PersonalLibrary, adding nodes: [PersonalLibrary.GroupNode] = []) throws -> SourceOverrides {
        let symbols = Set((value.groupNodes + nodes).map(\.key))
        let names = value.links.map(\.name) + value.chains.map(\.name) + symbols.sorted()
        return try SourceOverrides(editableNodes: value.servers.map(\.yaml) + names.map(symbol), groups: value.groups.map(\.yaml))
    }

    public static func document(_ value: PersonalLibrary) throws -> SourceDocument {
        for entry in value.servers { try entry.preferences?.validate() }
        for link in value.links { try link.preferences?.validate() }
        let ids = value.outlets + value.groups.map(\.id)
        guard Set(ids).count == ids.count else { throw SourceIssue.stale }
        let empty = try SourceYAML.document("{}", id: value.revision, version: value.revision)
        var doc = try adapter(value).merge(empty)
        // These validation symbols belong only to the groups that selected them.
        // Do not expose them as servers or as implicit include-all candidates.
        let symbols = Set(value.groupNodes.map(\.key))
        guard doc[.nodes].count == value.outlets.count + symbols.count else { throw SourceIssue.stale }
        doc.resources[.nodes]?.removeLast(symbols.count)
        for (group, row) in zip(value.groups, doc[.groups]) {
            let refs = group.memberNodes ?? []
            let keys = Set(refs.map(\.key))
            let names = Set(GroupSettings.list(row.values["proxies"]))
            guard keys.count == refs.count, names.intersection(symbols) == keys,
                  !symbols.contains(row.values["empty-fallback"] ?? ""),
                  refs.allSatisfy({ GroupSettings.validName($0.original) && !SourcePrivacy.sensitive($0.original) })
            else { throw SourceIssue.stale }
        }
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
                case .group(let id):
                    chain.mode == .fixed && hop == chain.relay &&
                    (hop.sourceID != nil || value.groups.contains { PersonalLibrary.key($0.id) == id })
                case .personal(let id): endpoints.contains(id)
                case .node(_, let name): GroupSettings.validName(name) && !SourcePrivacy.sensitive(name)
                }
            }
            guard valid, (chain.mode == .fixed) == (chain.relays.count == 1),
                  Set(chain.hops.map(value.resolvedHop)).count == chain.hops.count else {
                throw SourceIssue.invalid(String(localized: "请选择不同的中转和出口，多选模式至少需要两个中转。", table: "Proxies"))
            }
        }
        return doc
    }

    public static func applying(_ change: PersonalLibrary.Change, to old: PersonalLibrary) throws -> PersonalLibrary {
        var value = old
        var symbols = Set(old.groupNodes.map(\.key))
        var edits = try adapter(old)
        var doc = try document(old)
        func checkDelete(_ index: Int, _ kind: ResourceKind) throws {
            if let usage = doc.usages(of: kind, indices: [index], deleting: true).first {
                throw SourceIssue.invalid(String(localized: "仍被引用，请先处理\(usage)。", table: "Proxies"))
            }
        }
        switch change {
        case .resource(let action, let sources, let preferences, let nodes, let followGlobalTest):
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
                if let address = fields["url"], !KernelSettings.validTestAddress(address) {
                    throw SourceIssue.invalid(String(localized: "请填写有效的 HTTP 或 HTTPS 测速地址，不含账号、密码或片段。"))
                }
                let builtin = Set(GroupSettings.builtins).subtracting(["DIRECT", "REJECT"])
                guard !GroupSettings.includes("include-all-providers", fields), GroupSettings.list(fields["use"]).isEmpty,
                      builtin.isDisjoint(with: GroupSettings.list(fields["proxies"])) else {
                    throw SourceIssue.invalid(String(localized: "个人策略组支持配置节点、服务器、代理链、其他个人策略组、直连和拒绝。", table: "Proxies"))
                }
                let position = index ?? value.groups.count - 1
                if let followGlobalTest { value.groups[position].followGlobalTest = followGlobalTest ? true : nil }
                let members = Set(GroupSettings.list(fields["proxies"]))
                let provided = nodes + (value.groups[position].memberNodes ?? [])
                let byName = Dictionary(provided.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                let refs = byName.values.filter { members.contains($0.key) }.sorted { $0.key < $1.key }
                if !refs.isEmpty {
                    symbols.formUnion(refs.map(\.key))
                    edits = try adapter(old, adding: refs)
                    doc = try edits.merge(SourceYAML.document("{}", id: old.revision, version: old.revision))
                }
                value.groups[position].memberNodes = refs.isEmpty ? nil : refs
                value.groups[position].memberSources = GroupSettings.includes("include-all-proxies", fields) ? sources : nil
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
            guard !value.rules.exitOwners.contains(where: { $0.exit == .personal(id) }) else {
                throw SourceIssue.invalid(String(localized: "分流规则仍在使用此出口，请先更换规则出口或删除相关规则。", table: "Proxies"))
            }
            if value.chains.contains(where: { $0.relay == .group(PersonalLibrary.key(id)) }) {
                throw SourceIssue.invalid(String(localized: "策略组仍被代理链引用。", table: "Proxies"))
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
            symbols = Set(value.groupNodes.map(\.key))
            edits = try adapter(value)
        }
        value.revision = UUID()
        let next = try edits.merge(SourceYAML.document("{}", id: value.revision, version: value.revision))
        guard !next.mergeBlocked, next[.nodes].count == value.outlets.count + symbols.count, next[.groups].count == value.groups.count else {
            throw SourceIssue.invalid(String(localized: "名称冲突或引用失效，请检查后重试。", table: "Proxies"))
        }
        // The form adapter appends after virtual aliases and chains. Only owned
        // records belong in servers; never persist an editor-only reference row.
        for i in value.servers.indices {
            let position = i < old.servers.count ? i : next[.nodes].count - 1
            let row = next[.nodes][position]
            value.servers[i].yaml = row.yaml
        }
        for i in value.groups.indices { value.groups[i].yaml = next[.groups][i].yaml }
        _ = try document(value)
        return value
    }
}
