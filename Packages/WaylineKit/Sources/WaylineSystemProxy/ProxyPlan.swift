import WaylineDomain
import WaylineProxyService

extension ProxyPlan {
    public init(settings: AppSettings, live: ProxySettings) throws {
        guard live.credentialID == nil, settings.proxy.credentialID == nil else { throw Issue.authentication }
        let policy = settings.systemProxy
        guard !live.allowLan, !ListenerPorts(live).differsFrom(ListenerPorts(settings.proxy)),
              policy.issue(ports: live) == nil else { throw Issue.listeners }
        let web = live.listener(for: .http)?.port
        let socks = live.listener(for: .socks)?.port
        var entries = settings.bypass.bypassList
        if settings.bypass.bypassLAN {
            entries += ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10"]
        }
        self.init(http: policy.http ? web : nil, https: policy.https ? web : nil,
                  socks: policy.socks ? socks : nil, services: policy.automatic ? nil : policy.serviceIDs,
                  exceptions: try BypassSettings.parse(entries.joined(separator: "\n")),
                  simple: settings.bypass.excludeSimpleHostnames, reapply: policy.reapplyOnChange)
        try validate()
    }
}
