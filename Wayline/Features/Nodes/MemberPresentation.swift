import WaylineApplication
import WaylineDomain

extension MemberIdentity {
    @MainActor init(_ member: ProxyMember, personal: PersonalModel) {
        self.init(member, region: member.node.flatMap(personal.memberRegion))
    }
}

extension MemberDelay {
    init(node: ProxyNode, nodes: NodesViewModel, speed: KernelSettings.SpeedTest,
         untested: String = "—", compact: Bool = false, inline: Bool = false) {
        self.init(text: nodes.delayText(node.id, untested: untested),
                  level: nodes.latencyLevel(node.id, speed: speed), compact: compact, inline: inline)
    }
}

extension ProxySelection {
    @MainActor func memberLabel(_ group: ProxyGroup, personal: PersonalModel) -> MemberLabel {
        guard let member = selected(group) else { return MemberLabel(selectionLabel(group)) }
        return MemberIdentity(member, personal: personal).label(in: group)
    }
}

extension GlobalRoute.Result {
    /// Preserve the group or configuration prefix, even if it also contains a flag.
    @MainActor func memberLabel(personal: PersonalModel, title: String? = nil) -> MemberLabel {
        let name = title ?? label
        guard case .available(let member) = self, let node = member.node, name.hasSuffix(node.name) else {
            return MemberLabel(name)
        }
        let identity = MemberIdentity(member, personal: personal)
        return MemberLabel(node.name, region: identity.region, prefix: String(name.dropLast(node.name.count)))
    }
}
