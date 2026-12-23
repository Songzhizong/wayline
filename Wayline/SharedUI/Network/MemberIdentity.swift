import SwiftUI
import WaylineDomain

/// Strip a leading flag only for display. Keep raw names for search, storage and routing.
struct MemberIdentity {
    let member: ProxyMember
    let title: String
    let region: ServerRegion?

    init(_ member: ProxyMember, region override: ServerRegion? = nil) {
        self.member = member
        guard let node = member.node else {
            title = member == .direct ? String(localized: "直连") : member.name
            region = nil
            return
        }
        title = Self.displayName(node.name)
        region = override ?? ServerRegion.identify(name: node.name + " " + node.region)
    }

    static func displayName(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespaces)
        let first = name.first.map(String.init) ?? ""
        let hasFlag = first.unicodeScalars.count == 2 &&
            first.unicodeScalars.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) }
        let rest = hasFlag ? String(name.dropFirst()).trimmingCharacters(in: .whitespaces) : name
        return rest.isEmpty ? name : rest
    }

    func title(in group: ProxyGroup) -> String {
        let suffix = group.displayName(member).dropFirst(member.name.count)
        return title + suffix
    }

    @MainActor func label(in group: ProxyGroup? = nil) -> MemberLabel {
        let name = group?.displayName(member) ?? member.name
        return MemberLabel(name, region: region)
    }

    var kind: String {
        switch member.kind.lowercased() {
        case "vmess": "VMess"
        case "代理链": String(localized: "代理链")
        case "ss", "ssr", "vless", "http", "https", "socks5": member.kind.uppercased()
        default: if case .group = member { String(localized: "策略组") } else { member.kind }
        }
    }

    @MainActor @ViewBuilder func icon(_ size: CGFloat) -> some View {
        if let region {
            ServerRegionIcon(region: region, size: size)
        } else if member == .direct || member == .reject {
            Image(systemName: member == .direct ? "arrow.turn.up.right" : "nosign")
                .font(.system(size: size * 0.78)).frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// A compact label for a current selection or a native menu item.
struct MemberLabel: View {
    let title: String
    let region: ServerRegion?
    let size: CGFloat

    init(_ name: String, region: ServerRegion? = nil, size: CGFloat = 16, prefix: String = "") {
        self.title = prefix + (region == nil ? name : MemberIdentity.displayName(name))
        self.region = region
        self.size = size
    }

    /// Only call for visible source nodes, never a policy name or a masked value.
    static func sourceNode(_ name: String) -> MemberLabel {
        MemberLabel(name, region: name == "••••" ? nil : .identify(name: name))
    }

    static func sourceChoices(_ nodes: [String]) -> (String, String) -> AnyView {
        let names = Set(nodes)
        return { key, title in
            AnyView(names.contains(key) ? sourceNode(title) : MemberLabel(title))
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if let region { ServerRegionIcon(region: region, size: size) }
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
        }
    }

    @ViewBuilder var menuItem: some View {
        if let image = region?.menuImage {
            // Native macOS Picker and Toggle menus can suppress a Label's icon beside the checkmark.
            Text("\(Image(nsImage: image)) \(title)")
        } else {
            Text(verbatim: title)
        }
    }
}
