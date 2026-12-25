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

    public static let presets = [
        Self("Google", "https://www.google.com/generate_204"),
        Self("GitHub", "https://github.com/"),
        Self("ChatGPT", "https://chatgpt.com/"),
        Self("YouTube", "https://www.youtube.com/generate_204"),
        Self("Claude", "https://claude.ai/"),
        Self("GitLab", "https://gitlab.com/"),
        Self("Bing", "https://www.bing.com/"), Self("百度", "https://www.baidu.com/"),
        Self("Docker Hub", "https://hub.docker.com/"), Self("npm", "https://www.npmjs.com/"),
        Self("Gemini", "https://gemini.google.com/"), Self("Netflix", "https://www.netflix.com/"),
        Self("Disney+", "https://www.disneyplus.com/"), Self("Telegram", "https://web.telegram.org/"),
        Self("X", "https://x.com/"), Self("Reddit", "https://www.reddit.com/"),
        Self("哔哩哔哩", "https://www.bilibili.com/"), Self("知乎", "https://www.zhihu.com/"),
        Self("淘宝", "https://www.taobao.com/")
    ]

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
        case normal = "请求成功", forbidden = "访问受限", login = "需要认证"
        case timeout = "超时", tls = "证书错误", connection = "连接失败", redirect = "重定向失败"
        case unexpected = "响应异常", unavailable = "出口不可用", failed = "检测失败"
    }
    public enum ResponseSpeed: String, Sendable {
        case normal = "正常", slow = "较慢", verySlow = "很慢"
    }

    // Transport failures may carry elapsed time but have no HTTP response to grade.
    public var responseSpeed: ResponseSpeed? {
        guard code > 0, milliseconds > 0 else { return nil }
        if milliseconds < 1000 { return .normal }
        return milliseconds < 3000 ? .slow : .verySlow
    }

    public var accessTitle: String {
        if state == .normal && !(200...299).contains(code) { return String(localized: "符合预期", table: "Overview") }
        return NSLocalizedString(state.rawValue, comment: "")
    }

    public let state: State
    public let milliseconds: Int
    public let code: Int
    public let exit: String?
    public let exitRegion: ServerRegion?
    public let rule: String?
    public let samples: [ServiceSample]
    public let date = Date()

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

    public static func classify(code: Int, expected: Int?) -> State {
        if expected.map({ $0 == code }) ?? (200...299).contains(code) {
            return .normal
        }
        switch code {
        case 401: return .login
        case 403, 429, 451: return .forbidden
        default: return .unexpected
        }
    }
}
