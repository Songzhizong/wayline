import Foundation
import WaylineApplication
import WaylineDomain

extension OverviewModel {
    func refreshConnections(at date: Date = .now) {
        guard local == nil else { return }
        guard let started else { connections.update(nil, at: date); return }
        let plan = rulePlan
        let group = mode == .global ? global.target.flatMap { $0.hasPrefix("group:") ? String($0.dropFirst(6)) : nil } : primaryID
        let primary = mode == .direct ? Connection.Exit.direct : connectionExit(exit(.primary), group: group)
        connections.update(ConnectionContext(start: started, capture: power.capturing ? capture : nil,
            mode: mode, profile: profile, revision: personal.snapshotRevision, rules: plan.personal,
            targets: previewTargets, lan: settings.settings.bypass.bypassLAN, listeners: settings.settings.proxy,
            primary: primary, resolve: resolveConnection), at: date)
    }

    // Document-backed previews can use the same identities as the composed plan.
    // The lightweight dashboard has no source documents or compiled bindings.
    var previewTargets: [EffectiveConfiguration.Personal]? {
        personal.sources?.canLoadDocuments == true ? effective?.personal ?? [] : nil
    }

    private func connectionExit(_ member: ProxyMember?, group: String?) -> Connection.Exit {
        let source = proxies.groups.first { $0.id == group }
        let result: Connection.Result
        switch member {
        case .direct: result = .direct
        case .reject: result = .reject
        case .node: result = .proxy
        default: result = .unknown
        }
        let label = result == .direct ? "DIRECT" : result == .reject ? "REJECT" : member?.name ?? String(localized: "未知")
        let chain = personal.value.chains.first { PersonalLibrary.key($0.id) == member?.id }
        let hops = (chain?.mode == .fixed ? chain : nil)?.hops.compactMap { personal.catalog?.endpoint($0)?.name } ?? []
        let region = member.map { MemberIdentity($0, personal: personal) }?.region
        return .init(result, label, groupID: source?.id, group: source?.name, hops: hops, region: region)
    }

    private func resolveConnection(_ target: PersonalRule.Exit) -> Connection.Exit {
        switch target {
        case .defaultProxy, .configurationGroup:
            let route = global
            guard let token = route.ruleTarget(target), case .available(let member) = route.resolve(token) else { return .unknown }
            return connectionExit(member, group: token.hasPrefix("group:") ? String(token.dropFirst(6)) : nil)
        case .direct: return .direct
        case .reject: return .reject
        default: break
        }
        let item = outlet(target)
        guard !item.invalid, !item.checking else { return .unknown }
        if case .personal(let id) = target {
            let key = PersonalLibrary.key(id)
            if personal.groups.contains(where: { $0.id == key }) {
                return connectionExit(proxies.resolved(key), group: key)
            }
            if let node = personal.catalog?.byID[id] { return connectionExit(.node(node), group: nil) }
        }
        return .init(.proxy, item.title)
    }
}
