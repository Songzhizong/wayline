import Foundation
import WaylineApplication
import WaylineDomain

/// Stable IDs until a flow ends. A new sample never relabels an established connection.
@MainActor public final class MockConnections: ConnectionFeed {
    private typealias Process = Connection.Process
    private struct Request {
        let owner: Process
        let host: String
        let rule: String
        let rate: Int
        let client: String?
        var port = 443
        var udp = false
        init(_ owner: Process, _ host: String, _ rule: String, _ rate: Int, port: Int = 443, udp: Bool = false, client: String? = nil) {
            self.client = client
            self.owner = owner
            self.host = host
            self.rule = rule
            self.rate = rate
            self.port = port
            self.udp = udp
        }
    }

    private static func app(_ label: String, _ id: String, _ pid: Int, _ binary: String? = nil,
                            path: String? = nil) -> Process {
        let bundle = path ?? "/Applications/" + label + ".app"
        let name = binary ?? label
        return Process(app: label, bundleID: id, bundle: bundle, name: name,
                       path: bundle + "/Contents/MacOS/" + name, pid: pid)
    }

    private static let samples: [Request] = {
        let safari = app("Safari", "com.apple.Safari", 1201)
        let chrome = app("Chrome", "com.google.Chrome", 1202, "Google Chrome", path: "/Applications/Google Chrome.app")
        let tg = app("Telegram", "ru.keepcoder.Telegram", 1203)
        let code = Process(app: "VS Code", bundleID: "com.microsoft.VSCode", bundle: "/Applications/Visual Studio Code.app",
                           name: "Code Helper", path: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper", pid: 1204)
        let shell = Process(name: "ssh", path: "/usr/bin/ssh", pid: 1205)
        return [
            Request(safari, "www.google.com", "Google", 2300),
            Request(chrome, "www.baidu.com", "国内网站", 56),
            Request(tg, "api.telegram.org", "即时通讯", 1200),
            Request(safari, "static.icloud.com", "Apple", 4),
            Request(code, "marketplace.visualstudio.com", "开发工具", 68),
            Request(shell, "192.168.1.10", "局域网", 3, port: 22),
            Request(app("Docker", "com.docker.docker", 1206), "registry-1.docker.io", "开发工具", 4800),
            Request(safari, "www.apple.com", "Apple", 18),
            Request(code, "api.github.com", "开发工具", 128),
            Request(chrome, "i.ytimg.com", "YouTube", 94, udp: true),
            Request(chrome, "fonts.googleapis.com", "Google", 22),
            Request(app("Slack", "com.tinyspeck.slackmacgap", 1207), "slack.com", "MATCH", 8),
            Request(app("Spotify", "com.spotify.client", 1208), "open.spotify.com", "流媒体", 43),
            Request(tg, "203.0.113.18", "即时通讯", 8),
            Request(app("Finder", "com.apple.finder", 1209, path: "/System/Library/CoreServices/Finder.app"),
                    "192.168.1.5", "局域网", 0, port: 445),
            Request(Process(), "198.51.100.5", "MATCH", 12, udp: true),
            Request(chrome, "ads.example.org", "广告拦截", 0),
            Request(safari, "offline.example.org", "MATCH", 0)
        ]
    }()

    private var session: Date?
    private var capture: CaptureMode?
    private var listeners: ProxySettings?
    private var rows = [Int:Connection]()
    private var previous = Date.distantPast
    private var next = 0
    private var lastChange = Date.distantPast

    public var opened: ((Connection) -> Void)?
    private let preview: Bool
    private let requests: [Request]
    private let verification: Bool

    public init(preview: Bool = false, verification: Bool = false) {
        self.preview = preview
        self.verification = verification
        if verification {
            // Reconnect on a short cycle so the observer receives both existing and new flows.
            let safari = Self.app("Safari", "com.apple.Safari", 1201,
                                  path: URL(fileURLWithPath: "/Applications/Safari.app").resolvingSymlinksInPath().path)
            let shell = Process(name: "curl", path: "/usr/bin/curl")
            requests = [
                Request(safari, "login.example.org", "MATCH", 7),
                Request(safari, "media.example.org", "MATCH", 5),
                Request(shell, "api.openai.com", "MATCH", 21),
                Request(shell, "unknown.example.org", "MATCH", 3),
                Request(shell, "ambiguous.example.org", "MATCH", 4)
            ]
        } else {
            requests = Self.samples + (preview ? Self.reviewRequests : [])
        }
    }

    /// Used only by the isolated connection preview. These are editable, in-memory resources.
    nonisolated public static func previewLibrary() throws -> PersonalLibrary {
        var library = PersonalLibrary()
        let hk = PersonalLibrary.Entry(yaml: "{name: 香港中转, type: socks5, server: hk.example.org, port: 1080}")
        let sg = PersonalLibrary.Entry(yaml: "{name: 新加坡 02, type: socks5, server: sg.example.org, port: 1080}")
        let us = PersonalLibrary.Entry(yaml: "{name: 美国 01, type: socks5, server: us.example.org, port: 1080}")
        library.servers = [hk, sg, us]
        let chain = PersonalLibrary.Chain(name: "双跳代理", relay: hk.id, exit: us.id)
        library.chains = [chain]
        var tg = PersonalRule()
        tg.name = "TG 专用"
        tg.processes = ["Telegram"]
        tg.exit = .personal(sg.id)
        var code = PersonalRule()
        code.name = "开发工具"
        code.bundlePaths = ["/Applications/Visual Studio Code.app"]
        code.ports = "443"
        code.exit = .personal(us.id)
        var docker = PersonalRule()
        docker.name = "镜像下载"
        docker.addresses = ["*.docker.io"]
        docker.exit = .personal(chain.id)
        var blocked = PersonalRule()
        blocked.name = "阻止跟踪"
        blocked.addresses = ["tracker.example.org"]
        blocked.exit = .reject
        return try library.replacingRules([tg, code, docker, blocked])
    }

    private static let reviewRequests: [Request] = {
        let browser = app("Safari", "com.apple.Safari", 1201, path: URL(fileURLWithPath: "/Applications/Safari.app").resolvingSymlinksInPath().path)
        let chrome = app("Chrome", "com.google.Chrome", 1202, "Google Chrome", path: "/Applications/Google Chrome.app")
        let docker = app("Docker", "com.docker.docker", 1206)
        let xcode = app("Xcode", "com.apple.dt.Xcode", 1210)
        let music = app("音乐", "com.apple.Music", 1211, "Music", path: "/System/Applications/Music.app")
        return [
            Request(Process(), "www.example.org", "DomainKeyword", 580, client: "192.0.2.20"),
            Request(Process(), "192.0.2.12", "IPCIDR", 0, port: 80, client: "192.0.2.20"),
            Request(Process(), "www.example.org", "DomainKeyword", 720, client: "192.0.2.21"),
            Request(Process(), "cdn.example.net", "MATCH", 100, client: "192.0.2.21"),
            Request(Process(isCore: true), "us.example.org", "代理链中转", 0, port: 1080),
            Request(docker, "auth.docker.io", "容器服务", 12),
            Request(docker, "production.cloudflare.docker.io", "容器服务", 345),
            Request(xcode, "developer.apple.com", "Apple", 640),
            Request(xcode, "github.com", "开发工具", 78),
            Request(music, "music.apple.com", "Apple", 96),
            Request(browser, "api.ads.region.example.org", "MATCH", 86),
            Request(browser, "cdn.example.org", "DomainKeyword", 19, udp: true),
            Request(chrome, "www.youtube.com", "YouTube", 821, udp: true),
            Request(chrome, "tracker.example.org", "MATCH", 0),
            Request(chrome, "accounts.google.com", "Google", 9),
            Request(chrome, "docs.google.com", "Google", 81),
            Request(browser, "192.168.1.1", "局域网", 2, port: 8080),
            Request(Process(name: "git", path: "/usr/bin/git", pid: 1212), "github.com", "开发工具", 120, port: 22),
            Request(Process(name: "curl", path: "/usr/bin/curl", pid: 1213), "api.example.org", "MATCH", 4, port: 8443),
            Request(Process(), "2001:db8::42", "MATCH", 7, port: 853, udp: true),
            Request(Process(), "192.168.1.21", "局域网", 2, port: 5353, udp: true)
        ]
    }()

    public func close(_ ids: Set<UUID>) {
        rows = rows.filter { !ids.contains($0.value.id) }
    }

    public func sample(_ context: ConnectionContext, at date: Date) -> [Connection] {
        let fresh = session != context.start || capture != context.capture || listeners != context.listeners
        if fresh {
            rows.removeAll()
            session = context.start
            capture = context.capture
            listeners = context.listeners
            lastChange = date
            next = preview && !verification ? Self.samples.count : 0
        }
        let delta = max(0, Int(date.timeIntervalSince(previous).rounded()))
        previous = date
        var result = [Connection]()
        let cycle = date.timeIntervalSince(lastChange) >= (verification ? 3 : 8)
        if cycle {
            lastChange = date
            if verification {
                rows.removeAll()
            } else {
                rows[next] = nil
                next = (next + 1) % requests.count
            }
        }
        for (index, request) in requests.enumerated() {
            let existing = rows[index]
            guard fresh || existing != nil || cycle else { continue }
            guard var item = existing ?? open(request, index, context, date) else { continue }
            if item.failure != nil {
                item.ended = date
            } else {
                let tick = date.timeIntervalSince(item.started)
                item.down = Int(Double(request.rate * 1000) * (1 + 0.17 * sin(tick + Double(index))))
                item.up = item.down / 24
                item.downloaded += item.down * (existing == nil ? 0 : delta)
                item.uploaded += item.up * (existing == nil ? 0 : delta)
                rows[index] = item
            }
            if existing == nil { opened?(item) }
            result.append(item)
        }
        return result
    }

    private func open(_ request: Request, _ index: Int, _ context: ConnectionContext, _ date: Date) -> Connection? {
        if request.owner.isCore {
            return Connection(session: context.start, started: date, process: request.owner, host: request.host,
                ip: nil, port: request.port, transport: "TCP", inbound: "Inner", capture: "内核内部", domainSource: nil,
                origin: .kernel, rule: request.rule, exit: .init(.proxy, "香港中转"),
                revision: context.revision, profile: context.profile,
                relayPaths: [.init(chain: "双跳代理", finalNode: "美国 01")])
        }
        let lan = request.host.hasPrefix("192.168.")
        let numeric = lan || request.host.first?.isNumber == true
        let ip = numeric ? request.host : "203.0.113.\(index + 1)"
        let inbound: String
        if context.capture == .tun && request.client == nil && ((index != 7 && !(preview && request.owner.name == "curl")) || !context.listeners.hasListener) {
            inbound = "TUN"
        } else if context.listeners.socksAddress != nil &&
                    (request.udp || request.port != 443 || index.isMultiple(of: 3) || context.listeners.httpAddress == nil) {
            inbound = "SOCKS5"
        } else if context.listeners.httpAddress != nil && !request.udp {
            inbound = "HTTP"
        } else { return nil }
        let transport = request.udp ? "UDP" : "TCP"
        var origin = Connection.Origin.configuration
        var rule = request.rule
        var ruleID: UUID?
        var detail = ""
        var exit = context.primary
        let sniffed = verification && request.host == "media.example.org" ? "cdn.example.net" : nil
        let hit = context.rules.first(where: {
            RuleCoverage.matches($0, process: request.owner, hosts: [sniffed ?? request.host, ip], port: request.port, transport: transport)
        })
        if hit == nil, inbound == "TUN", lan, context.lan {
            origin = .preference
            rule = "局域网直连"
            exit = .direct
        } else if context.mode != .rule {
            origin = .mode
            rule = context.mode == .direct ? "默认直连" : "全局出口"
            if context.mode == .direct { exit = .direct }
        } else {
            switch request.rule {
            case "Apple", "国内网站", "局域网", "IPCIDR": exit = .direct
            case "广告拦截": exit = .reject
            case "MATCH": origin = .fallback
            default: break
            }
            switch request.rule {
            case "DomainKeyword": detail = "example"
            case "IPCIDR": detail = "192.0.2.0/24"
            default: detail = "示例配置 · " + request.rule
            }
        }
        if let hit {
            origin = .personal
            ruleID = hit.id
            rule = hit.name
            if hit.exit != .unassigned { exit = hit.exit.map(context.resolve) ?? .unknown }
            detail = (hit.applications.map(\.value) + hit.addresses + [hit.ports, hit.transport.rawValue])
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let ambiguous = verification && request.host == "ambiguous.example.org"
        if ambiguous { ruleID = nil; origin = .unknown; rule = ""; detail = "" }
        if verification && request.host == "unknown.example.org" { exit = .unknown }
        let source = inbound == "TUN" ? String(localized: "Fake-IP 映射", table: "Connections") : String(localized: "代理请求", table: "Connections")
        let listener = context.listeners.listener(for: inbound == "HTTP" ? .http : .socks)
        let client = Connection.Source(request.client == nil ? .local : .lan,
                                       ip: request.client ?? (inbound == "TUN" ? "198.18.0.1" : "127.0.0.1"),
                                       port: 52000 + index, inboundPort: inbound == "TUN" ? nil : listener?.port)
        var row = Connection(session: context.start, started: date, process: request.owner, host: numeric ? nil : request.host,
                             ip: ip, port: request.port, transport: transport, inbound: inbound,
                             capture: request.client == nil ? context.capture?.rawValue ?? "仅本地代理" : "局域网共享",
                             domainSource: numeric ? nil : source,
                             origin: origin, rule: rule, ruleID: ruleID, ruleDetail: detail,
                             exit: exit, revision: context.revision, profile: context.profile, source: client)
        row.sniffHost = sniffed
        if ambiguous {
            let matches = context.rules.filter { $0.addresses.contains(request.host) }
            row.candidates = matches.map(\.name)
            row.candidateRuleIDs = Set(matches.map(\.id))
        }
        if let ruleID, exit.result != .unknown {
            if let targets = context.targets {
                if let binding = targets.first(where: { $0.id == ruleID }) { row.outletIDs = [binding.target] }
            } else { row.outletIDs = ["preview"] }
        }
        if exit.result == .reject { row.failure = "命中拒绝规则" }
        else if !verification && origin == .personal && exit.result == .unknown { row.failure = "指定出口不可用，已阻止回退" }
        else if request.host == "offline.example.org" { row.failure = "连接超时" }
        return row
    }
}

extension MockEngine {
    /// Mirror the first-run marker of a newly initialized in-memory rule library.
    public nonisolated static func initialRules(_ groups: [PersonalRule], services: RoutingServices) throws -> PersonalLibrary {
        var library = try PersonalLibrary().binding(services).replacingRules(groups)
        library.isInitialRuleSet = true
        return library
    }
}
