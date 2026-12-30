import Foundation
import WaylineDomain

/// A global pin is separate from group membership and group selections.
public struct GlobalRoute: Sendable {
    public let selection: ProxySelection
    public let sources: [ConfigurationCatalog]
    public let personal: [ProxyMember]
    public let automatic: String?
    public let pin: String?
    public var target: String? { pin ?? automatic }
    public var profile: String { selection.profile }
    public var groups: [ProxyMember] {
        selection.groups.filter { !$0.id.hasPrefix("personal:") }.map { .group(id: $0.id, name: $0.name) }
    }

    public init(selection: ProxySelection, sources: [ConfigurationCatalog], library: PersonalCatalog?,
                primary: String?, pin: String?) {
        self.selection = selection.reconciling(sources)
        self.sources = sources.filter { !$0.blocked }
        self.pin = pin
        var entries = [ProxyMember]()
        if let library {
            entries = (library.servers + library.chains).filter { !library.unresolved.contains($0.id) }.map(ProxyMember.node)
            entries += library.groups.map { .group(id: $0.id, name: $0.name) }
        }
        personal = entries
        let own = selection.groups.filter { !$0.id.hasPrefix("personal:") }
        automatic = primary ?? (own.count == 1 ? "group:" + own[0].id : nil)
    }

    public func member(_ id: String) -> ProxyMember? {
        if id.hasPrefix("group:") {
            let raw = String(id.dropFirst(6))
            return selection.groups.first { $0.id == raw }.map { .group(id: raw, name: $0.name) }
        }
        if id.hasPrefix("personal:") { return personal.first { $0.id == id } }
        return sources.first { id.hasPrefix($0.key + ":") }?.node(id: id).map(ProxyMember.node)
    }

    public enum Result: Equatable, Sendable {
        case available(ProxyMember), missing, pending, unselected
        public var usable: Bool {
            if case .available = self { return true }
            return false
        }
        public var label: String {
            switch self {
            case .available(let value): value.name
            case .missing: String(localized: "出口失效")
            case .pending: String(localized: "集合待加载", table: "Proxies")
            case .unselected: String(localized: "选择出口")
            }
        }
    }

    /// Manual groups follow their saved selection. Policy groups have no known final node in preview.
    public func resolve(_ id: String?) -> Result { resolve(id, compiling: false) }

    // A declared provider group can only be verified after native loading.
    func canCompile(_ id: String?) -> Bool {
        let value = resolve(id, compiling: true)
        return value.usable || value == .pending
    }

    private func resolve(_ id: String?, compiling: Bool) -> Result {
        guard let id else { return .unselected }
        guard var value = member(id) else { return .missing }
        var seen = Set<String>()
        while case .group(let key, _) = value {
            guard seen.insert(key).inserted, let group = selection.groups.first(where: { $0.id == key }) else { return .missing }
            if compiling && group.pendingProviders && (!selection.hasPin(group) || selection.poolChoice(group) != nil) {
                return .pending
            }
            if group.members.isEmpty { return group.pendingProviders ? .pending : .missing }
            if group.mode != .select {
                return group.members.contains { $0 != .direct && $0 != .reject } ? .available(value) : .missing
            }
            guard let next = selection.selected(group) else { return .missing }
            value = next
        }
        return value.node == nil ? .missing : .available(value)
    }

    /// Rule targets are independent of the global pin. Keep the group token for Mihomo.
    public func ruleTarget(_ exit: PersonalRule.Exit) -> String? {
        ruleTarget(exit, compiling: false)
    }

    func ruleTarget(_ exit: PersonalRule.Exit, compiling: Bool) -> String? {
        guard let active = sources.first(where: { $0.key == profile }) else { return nil }
        let token: String?
        switch exit {
        case .defaultProxy: token = automatic
        case .configurationGroup(let source, let name) where source == active.id:
            token = groups.first { $0.name.utf8.elementsEqual(name.utf8) }?.id
        default: return nil
        }
        return (compiling ? canCompile(token) : resolve(token).usable) ? token : nil
    }

    public var result: Result { resolve(target) }

    public var label: String {
        guard let target, let entry = member(target) else { return result.label }
        if case .node(let node) = entry {
            return target.hasPrefix(profile + ":") || target.hasPrefix("personal:") ? node.name : node.source + " / " + node.name
        }
        let detail = result.label
        return entry.name == detail ? detail : entry.name + " · " + detail
    }

    public func protects(_ token: String) -> Bool {
        var next = target
        var seen = Set<String>()
        while let id = next, seen.insert(id).inserted {
            if id == token || id == "group:" + token { return true }
            guard case .group(let key, _) = member(id),
                  let group = selection.groups.first(where: { $0.id == key }), group.mode == .select else { break }
            next = selection.selected(group)?.id
        }
        return false
    }

    /// Validate before changing either the mode or the profile, including when switching configurations.
    @discardableResult
    public func apply(to state: inout SessionState) -> Bool {
        guard result.usable else { return false }
        if state.globalExits == nil { state.globalExits = [:] }
        state.globalExits?[profile] = pin
        state.mockProfile = profile
        state.mockMode = RoutingMode.global.rawValue
        return true
    }
}
