import SwiftUI
import WaylineDomain

/// The batch override lives only in PersonalList. Only the editor persists an address.
struct ChainTarget {
    enum Choice: Hashable { case individual, global, preset(String), custom }
    var choice: Choice
    var custom = ""

    static let presets: [ServiceTarget] = {
        var google = ServiceTarget("Google", "https://www.gstatic.com/generate_204")
        google.icon = "google"
        var cloudflare = ServiceTarget("Cloudflare", "https://cp.cloudflare.com/generate_204")
        cloudflare.icon = "cloud"
        var claude = ServiceTarget.presets[4]
        claude.icon = "claude"
        return [google, cloudflare] + ServiceTarget.defaults.dropFirst() + [claude]
    }()

    init(choice: Choice) { self.choice = choice }

    init(saved: String?) {
        guard let saved else { choice = .global; return }
        if Self.presets.contains(where: { $0.address == saved }) { choice = .preset(saved) }
        else { choice = .custom; custom = saved }
    }

    var address: String? {
        switch choice {
        case .individual, .global: nil
        case .preset(let value): value
        case .custom: custom.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var valid: Bool { address.map { ServiceTarget(String(localized: "测速"), $0).valid } ?? true }

    static func display(_ address: String) -> ServiceTarget {
        if let preset = presets.first(where: { $0.address == address }) { return preset }
        return ServiceTarget(URLComponents(string: address)?.host ?? String(localized: "自定义"), address)
    }

    static func choices(batch: Bool) -> [(Choice, String)] {
        var options: [(Choice, String)] = batch ? [(.individual, String(localized: "按各自目标", table: "Proxies")), (.global, String(localized: "统一用全局地址", table: "Proxies"))] : [(.global, String(localized: "跟随全局设置", table: "Proxies"))]
        options += presets.map { (.preset($0.address), $0.name) }
        options.append((.custom, String(localized: "自定义 URL", table: "Proxies")))
        return options
    }
}

struct ChainTargetField: View {
    @Binding var target: ChainTarget

    var body: some View {
        WaylineFormField(title: String(localized: "自定义测速地址")) {
            WaylineTextField(title: String(localized: "自定义测速地址"), text: $target.custom,
                             prompt: "https://example.com/health", invalid: !target.valid)
            if !target.valid {
                WaylineNotice(String(localized: "请填写 HTTP 或 HTTPS 地址，不含账号、密码或片段。", table: "Proxies"))
            }
        }
    }
}
