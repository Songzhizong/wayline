import SwiftUI

enum RoutingGlyph: Equatable {
    case group, direct, reject, follow
    case service, globe, network, cloud, office, server
    case subscription, localProfile, sources, proxyProviders, ruleProviders, yaml
    case rule, ruleGroup, proxy, currentPath, selection, verification
    case systemProxy, localProxy, dnsServer, port, shield, credentials, inactiveShield
    case traffic, activeSources, connection, analysis, history, diagnostics, logs
    case system(String)

    static func profile(local: Bool?) -> Self {
        guard let local else { return .sources }
        return local ? .localProfile : .subscription
    }

    static func serviceIcon(_ identifier: String) -> Self {
        switch identifier {
        case "server.rack": .server
        case "network": .network
        case "cloud": .cloud
        case "building.2": .office
        default: .globe
        }
    }

    @MainActor private static func artwork(_ name: String, fallback: String) -> Image {
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else {
            return Image(systemName: fallback).resizable()
        }
        return Image(nsImage: image).renderingMode(.original).resizable().interpolation(.high)
    }

    @MainActor private static let groupImage = artwork("PolicyGroup", fallback: "square.3.layers.3d")
    @MainActor private static let directImage = artwork("RouteDirect", fallback: "arrow.right.circle.fill")
    @MainActor private static let rejectImage = artwork("RuleReject", fallback: "minus.circle.fill")
    @MainActor private static let followImage = artwork("RouteFollow", fallback: "arrow.triangle.branch")

    @MainActor private static let serviceImage = artwork("GenericService", fallback: "square.stack.3d.up")
    @MainActor private static let globeImage = artwork("RuleNetwork", fallback: "globe")
    @MainActor private static let networkImage = artwork("ServiceNetwork", fallback: "network")
    @MainActor private static let cloudImage = artwork("ServiceCloud", fallback: "cloud")
    @MainActor private static let officeImage = artwork("ServiceOffice", fallback: "building.2")
    @MainActor private static let serverImage = artwork("RegionLocal", fallback: "server.rack")

    @MainActor private static let subscriptionImage = artwork("OnlineSubscription", fallback: "link")
    @MainActor private static let localProfileImage = artwork("LocalProfile", fallback: "doc.text")
    @MainActor private static let sourcesImage = artwork("ConfigurationSources", fallback: "tray.full")
    @MainActor private static let proxyProvidersImage = artwork("ProxyProviders", fallback: "square.stack.3d.up")
    @MainActor private static let ruleProvidersImage = artwork("RuleProviders", fallback: "books.vertical")
    @MainActor private static let yamlImage = artwork("YAMLDocument", fallback: "chevron.left.forwardslash.chevron.right")

    @MainActor private static let ruleImage = artwork("RoutingRule", fallback: "list.bullet")
    @MainActor private static let ruleGroupImage = artwork("RuleGroup", fallback: "folder.fill")
    @MainActor private static let proxyImage = artwork("ProxyExit", fallback: "paperplane")
    @MainActor private static let currentPathImage = artwork("CurrentRoute", fallback: "arrow.triangle.branch")
    @MainActor private static let selectionImage = artwork("ServiceSelection", fallback: "point.topleft.down.to.point.bottomright.curvepath")
    @MainActor private static let verificationImage = artwork("RouteVerification", fallback: "checkmark.circle")

    @MainActor private static let systemProxyImage = artwork("SystemProxy", fallback: "desktopcomputer")
    @MainActor private static let localProxyImage = artwork("LocalProxy", fallback: "powerplug.fill")
    @MainActor private static let dnsServerImage = artwork("DNSServer", fallback: "server.rack")
    @MainActor private static let portImage = artwork("RulePort", fallback: "cable.connector")
    @MainActor private static let shieldImage = artwork("SecurityShield", fallback: "checkmark.shield")
    @MainActor private static let credentialsImage = artwork("AuthenticationKey", fallback: "key")
    @MainActor private static let inactiveShieldImage = artwork("SecurityShieldInactive", fallback: "shield")

    @MainActor private static let trafficImage = artwork("TrafficVolume", fallback: "arrow.up.arrow.down")
    @MainActor private static let activeSourcesImage = artwork("ActiveSources", fallback: "square.grid.2x2.fill")
    @MainActor private static let connectionImage = artwork("NetworkConnection", fallback: "waveform.path.ecg")
    @MainActor private static let analysisImage = artwork("NetworkAnalysis", fallback: "chart.bar.xaxis")
    @MainActor private static let historyImage = artwork("ActivityHistory", fallback: "clock")
    @MainActor private static let diagnosticsImage = artwork("Diagnostics", fallback: "waveform.path.ecg")
    @MainActor private static let logsImage = artwork("SessionLogs", fallback: "doc.text")

    @MainActor var image: Image {
        switch self {
        case .group: Self.groupImage
        case .direct: Self.directImage
        case .reject: Self.rejectImage
        case .follow: Self.followImage
        case .service: Self.serviceImage
        case .globe: Self.globeImage
        case .network: Self.networkImage
        case .cloud: Self.cloudImage
        case .office: Self.officeImage
        case .server: Self.serverImage
        case .subscription: Self.subscriptionImage
        case .localProfile: Self.localProfileImage
        case .sources: Self.sourcesImage
        case .proxyProviders: Self.proxyProvidersImage
        case .ruleProviders: Self.ruleProvidersImage
        case .yaml: Self.yamlImage
        case .rule: Self.ruleImage
        case .ruleGroup: Self.ruleGroupImage
        case .proxy: Self.proxyImage
        case .currentPath: Self.currentPathImage
        case .selection: Self.selectionImage
        case .verification: Self.verificationImage
        case .systemProxy: Self.systemProxyImage
        case .localProxy: Self.localProxyImage
        case .dnsServer: Self.dnsServerImage
        case .port: Self.portImage
        case .shield: Self.shieldImage
        case .credentials: Self.credentialsImage
        case .inactiveShield: Self.inactiveShieldImage
        case .traffic: Self.trafficImage
        case .activeSources: Self.activeSourcesImage
        case .connection: Self.connectionImage
        case .analysis: Self.analysisImage
        case .history: Self.historyImage
        case .diagnostics: Self.diagnosticsImage
        case .logs: Self.logsImage
        case .system(let symbol): Image(systemName: symbol)
        }
    }

    @MainActor func label(_ title: String, size: CGFloat = 16) -> some View {
        Label { Text(title) } icon: { icon(size) }
    }

    @MainActor @ViewBuilder func icon(_ size: CGFloat) -> some View {
        if case .system = self {
            image
        } else {
            image.frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}
