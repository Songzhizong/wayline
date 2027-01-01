import Foundation

public struct ServiceTarget: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var address: String
    public var outlet = ""
    public var timeout = 5
    public var method = "GET"
    public var follow = true
    public var expected: Int?
    public var icon: String?

    public init(_ name: String = "", _ address: String = "") {
        self.name = name
        self.address = address
    }

    public var valid: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 64,
              address.utf8.count <= 4096, !address.contains("\\"), !address.contains(where: \.isWhitespace),
              let url = URLComponents(string: address), ["https","http"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false, url.user == nil, url.password == nil, url.fragment == nil,
              url.url != nil, (1...65535).contains(url.port ?? 80) else { return false }
        return (1...30).contains(timeout) && ["GET","HEAD"].contains(method)
            && (200...599).contains(expected ?? 200)
    }

    // Keep routing metadata out of saved targets. Editing a URL must drop its association.
    private struct Preset: Sendable {
        let target: ServiceTarget
        let serviceID: String?
        let previous: String?

        init(_ name: String, _ address: String, _ serviceID: String? = nil, previous: String? = nil) {
            target = ServiceTarget(name, address)
            self.serviceID = serviceID
            self.previous = previous
        }
    }

    private static let definitions: [Preset] = [
        .init("Google", "https://www.google.com/generate_204"),
        .init("GitHub", "https://github.com/", "github"),
        .init("ChatGPT", "https://chatgpt.com/", "openai"),
        .init("YouTube", "https://www.youtube.com/generate_204", "youtube"),
        .init("Claude", "https://claude.ai/robots.txt", "claude", previous: "https://claude.ai/"),
        .init("GitLab", "https://gitlab.com/explore", "gitlab", previous: "https://gitlab.com/"),
        .init("Bing", "https://www.bing.com/"),
        .init("百度", "https://www.baidu.com/"),
        .init("Docker Hub", "https://hub.docker.com/", "docker"),
        .init("npm", "https://registry.npmjs.org/-/ping", "npm", previous: "https://www.npmjs.com/"),
        .init("Gemini", "https://gemini.google.com/", "google-ai"),
        .init("Netflix", "https://www.netflix.com/", "netflix"),
        .init("Disney+", "https://www.disneyplus.com/", "disney-plus"),
        .init("Telegram", "https://web.telegram.org/", "telegram"),
        .init("X", "https://x.com/", "x"),
        .init("Reddit", "https://www.reddit.com/", "reddit"),
        .init("哔哩哔哩", "https://www.bilibili.com/"),
        .init("知乎", "https://www.zhihu.com/"),
        .init("淘宝", "https://www.taobao.com/"),
        .init("Grok", "https://grok.com/", "grok"),
        .init("Perplexity", "https://www.perplexity.ai/robots.txt", "perplexity"),
        .init("Cursor", "https://cursor.com/", "cursor"),
        .init("GitHub Copilot", "https://api.githubcopilot.com/_ping", "github-copilot"),
        .init("Spotify", "https://open.spotify.com/", "spotify"),
        .init("Prime Video", "https://www.primevideo.com/", "prime-video"),
        .init("Twitch", "https://www.twitch.tv/", "twitch"),
        .init("Instagram", "https://www.instagram.com/", "instagram"),
        .init("Facebook", "https://www.facebook.com/", "facebook"),
        .init("WhatsApp", "https://web.whatsapp.com/", "whatsapp"),
        .init("Discord", "https://discord.com/", "discord"),
        .init("TikTok", "https://www.tiktok.com/", "tiktok"),
        .init("Steam", "https://store.steampowered.com/", "steam"),
        .init("Epic Games", "https://status.epicgames.com/api/v2/status.json", "epic-games"),
        .init("PlayStation", "https://www.playstation.com/", "playstation"),
        .init("Xbox", "https://www.xbox.com/", "xbox"),
        .init("Notion", "https://www.notion.com/", "notion"),
        .init("Slack", "https://slack.com/", "slack"),
        .init("Dropbox", "https://www.dropbox.com/", "dropbox"),
    ]

    public static let presets = definitions.map(\.target)
    package static let serviceIDs: [String: String] = {
        var ids = [String: String]()
        for preset in definitions {
            guard let id = preset.serviceID else { continue }
            ids[preset.target.address] = id
            if let previous = preset.previous { ids[previous] = id }
        }
        return ids
    }()

    public static let defaults = Array(presets.prefix(3)) + [presets[4]]
}

public struct ServiceSample: Decodable, Sendable, Equatable {
    public enum Phase: String, Decodable, Sendable {
        case prepare, tcp, tunnel, connect, tlsReply, tls, tunnelTLS, send, headers
    }

    public struct Step: Decodable, Sendable, Equatable {
        public let phase: Phase
        public let ms: Int

        public init(_ phase: Phase, _ ms: Int) {
            self.phase = phase
            self.ms = ms
        }
    }

    public let hop: Int
    public let retry: Bool
    public let failed: Bool
    public let steps: [Step]
    public var failedPhase: Phase? { failed ? steps.last?.phase : nil }

    public init(hop: Int = 0, retry: Bool = false, failed: Bool = false, steps: [Step]) {
        self.hop = hop
        self.retry = retry
        self.failed = failed
        self.steps = steps
    }
}

public struct ServiceResult: Sendable, Equatable {
    public enum State: String, Sendable {
        case normal = "请求成功", reachable = "网络连通", forbidden = "访问受限", login = "需要认证"
        case timeout = "超时", tls = "证书错误", connection = "连接失败", redirect = "重定向失败"
        case localResource = "本机资源不足"
        case unexpected = "响应异常", unavailable = "出口不可用", failed = "检测失败"
    }
    public enum ResponseSpeed: String, Sendable {
        case normal = "正常", slow = "较慢", verySlow = "很慢"
    }

    // Transport failures may carry elapsed time but have no HTTP response to grade.
    public var responseSpeed: ResponseSpeed? {
        guard (100...599).contains(code), milliseconds > 0 else { return nil }
        if milliseconds < 1000 { return .normal }
        return milliseconds < 3000 ? .slow : .verySlow
    }

    // A local resource failure gives no evidence about the service or its route.
    public var isServiceIssue: Bool { state != .normal && state != .localResource }

    public var passed: Bool {
        state == .normal || state == .reachable
    }

    public var accessTitle: String {
        if state == .normal && !(200...299).contains(code) { return String(localized: "符合预期", table: "Overview") }
        return NSLocalizedString(state.rawValue, comment: "")
    }

    public var httpStatus: String? {
        let meaning: String
        switch code {
        case 101: meaning = String(localized: "切换协议", table: "Overview")
        case 100...199: meaning = String(localized: "信息响应", table: "Overview")
        case 201: meaning = String(localized: "已创建", table: "Overview")
        case 202: meaning = String(localized: "已接受", table: "Overview")
        case 204: meaning = String(localized: "无内容", table: "Overview")
        case 206: meaning = String(localized: "部分内容", table: "Overview")
        case 200...299: meaning = String(localized: "请求成功")
        case 301, 308: meaning = String(localized: "永久重定向", table: "Overview")
        case 302, 307: meaning = String(localized: "临时重定向", table: "Overview")
        case 303: meaning = String(localized: "查看其他资源", table: "Overview")
        case 304: meaning = String(localized: "未修改", table: "Overview")
        case 300...399: meaning = String(localized: "重定向", table: "Overview")
        case 400: meaning = String(localized: "请求无效", table: "Overview")
        case 401: meaning = String(localized: "需要认证")
        case 403: meaning = String(localized: "请求被拒绝", table: "Overview")
        case 404: meaning = String(localized: "未找到资源", table: "Overview")
        case 405: meaning = String(localized: "方法不允许", table: "Overview")
        case 407: meaning = String(localized: "需要代理认证", table: "Overview")
        case 408: meaning = String(localized: "请求超时", table: "Overview")
        case 409: meaning = String(localized: "资源冲突", table: "Overview")
        case 410: meaning = String(localized: "资源已移除", table: "Overview")
        case 413: meaning = String(localized: "请求内容过大", table: "Overview")
        case 415: meaning = String(localized: "不支持的媒体类型", table: "Overview")
        case 422: meaning = String(localized: "无法处理请求内容", table: "Overview")
        case 429: meaning = String(localized: "请求过于频繁", table: "Overview")
        case 451: meaning = String(localized: "因法律原因不可用", table: "Overview")
        case 400...499: meaning = String(localized: "客户端错误", table: "Overview")
        case 500: meaning = String(localized: "服务器内部错误", table: "Overview")
        case 501: meaning = String(localized: "未实现", table: "Overview")
        case 502: meaning = String(localized: "网关错误", table: "Overview")
        case 503: meaning = String(localized: "服务暂不可用", table: "Overview")
        case 504: meaning = String(localized: "网关超时", table: "Overview")
        case 505: meaning = String(localized: "协议版本不受支持", table: "Overview")
        case 500...599: meaning = String(localized: "服务器错误", table: "Overview")
        default: return nil
        }
        return "\(code) · \(meaning)"
    }

    public let state: State
    public let milliseconds: Int
    public let code: Int
    public let exit: String?
    public let exitRegion: ServerRegion?
    public let rule: String?
    public let samples: [ServiceSample]
    public let date = Date()

    /// Earlier dial attempts may have failed before a successful retry.
    public var failedPhase: ServiceSample.Phase? {
        guard code == 0 else { return nil }
        return samples.last?.failedPhase
    }

    public init(_ state: State, milliseconds: Int = 0, code: Int = 0,
                outlet: Connection.Exit = .unknown, rule: String? = nil, samples: [ServiceSample] = []) {
        let exit: String? = switch outlet.result {
        case .proxy: outlet.name
        case .direct, .reject: NSLocalizedString(outlet.result.rawValue, comment: "")
        case .unknown: nil
        }
        self.state = state
        self.milliseconds = milliseconds
        self.code = code
        self.exit = exit
        self.exitRegion = outlet.region
        self.rule = rule
        self.samples = samples
    }

    /// A probe only describes its own request. Do not infer the original app's result.
    public var guidance: String? {
        guard !passed else { return nil }
        switch state {
        case .localResource:
            return String(localized: "本机资源不足，请稍后重试。此次检测无法判断线路是否可用。", table: "Overview")
        case .unavailable:
            return String(localized: "检查指定出口是否仍在当前配置中，并核对最近的订阅变化。", table: "Overview")
        case .tls:
            return String(localized: "请核对检测域名、证书和系统时间。", table: "Overview")
        case .redirect:
            return String(localized: "检查检测地址和跟随重定向设置。", table: "Overview")
        case .timeout where failedPhase == .headers:
            return String(localized: "等待响应头超时。可用其他出口检测同一地址。", table: "Overview")
        default:
            switch code {
            case 401, 407: return String(localized: "检测请求需要认证，请核对检测目标和认证要求。", table: "Overview")
            case 403, 451: return String(localized: "本次请求受限。请核对访问条件，并比较其他出口的响应。", table: "Overview")
            case 429: return String(localized: "请求过于频繁，请稍后再测。", table: "Overview")
            case 100...599: return String(localized: "已收到响应，请核对检测地址和预期状态码。", table: "Overview")
            default: return String(localized: "请重测或比较其他出口，并在原应用中重试。", table: "Overview")
            }
        }
    }

    public static func classify(code: Int, expected: Int?) -> State {
        guard (100...599).contains(code) else { return .unexpected }
        guard let expected else { return (200...299).contains(code) ? .normal : .reachable }
        if code == expected { return .normal }
        switch code {
        case 401: return .login
        case 403, 429, 451: return .forbidden
        default: return .unexpected
        }
    }
}
