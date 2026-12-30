import Foundation
import WaylineDomain
import WaylineRuntimeAPI

extension ProviderGroupState {
    func group(_ source: ProxyGroup, names: RuntimeNames, live: Bool) -> ProxyGroup {
        var seen = Set<String>(), shadowed = Set<String>()
        var selected: String?
        let members = Members.compactMap { item -> ProxyMember? in
            let member: ProxyMember
            if let existing = names.reverse[item.ID]?.compactMap(source.member(id:)).first {
                member = existing
            } else if let title = names.poolTitles[item.ID], let origin = names.poolMembers[item.ID],
                      let id = names.reverse[item.ID]?.first {
                member = .node(.init(id: id, name: title, region: "", source: names.providerTitles[origin.pool] ?? source.name, transport: item.Kind))
            } else if let pool = names.providerTitles[item.Provider], item.ID.hasPrefix("wl_pick_") {
                member = .node(.init(id: item.ID, name: item.Name, region: "", source: pool, transport: item.Kind))
            } else {
                // EmptyFallback isn't a member.
                return nil
            }
            if item.Ambiguous == true { shadowed.insert(member.id) }
            guard seen.insert(member.id).inserted else { return nil }
            if Current == item.ID { selected = member.id }
            return member
        }
        return ProxyGroup(id: source.id, name: source.name, mode: source.mode, members: members,
                          currentID: selected, providerFailure: Failed, liveSelection: live, shadowedIDs: shadowed, addedIDs: source.addedIDs)
    }
}

extension MihomoBridge {
    public func providerGroup(_ group: ProxyGroup, in state: Active) async throws -> ProxyGroup? {
        let names = state.candidate.output.names
        guard let id = names.forward["group:" + group.id] else { return nil }
        guard let value = try await state.controller.group(id) else { throw RuntimeFailure.mismatch }
        return value.group(group, names: names, live: true)
    }

    public func previewGroup(_ group: ProxyGroup, input: RuntimeConfiguration) async throws -> ProxyGroup {
        let output = try MihomoCompiler.compile(input, preview: true)
        let name = try output.names.resolve("group:" + group.id)
        let report = try await checker.preview(output)
        guard let value = report.groups?[name] else { throw report.failure(for: output) }
        return value.group(group, names: output.names, live: false)
    }
}
