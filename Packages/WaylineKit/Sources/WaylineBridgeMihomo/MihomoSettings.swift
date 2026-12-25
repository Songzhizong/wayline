import Foundation
import WaylineRuntimeAPI
import WaylineDomain
import Yams

enum MihomoSettings {
    static func compile(_ input: RuntimeConfiguration) throws -> [String: Node] {
        let settings = input.settings
        let proxy = settings.proxy
        var kernel = settings.kernel
        if input.target.dailyTUN {
            guard settings.tun == TUNSettings(), kernel.interfaceName.isEmpty else {
                throw CompilationDiagnostic("tun_options", String(localized: "基础 TUN 只支持默认 TUN 参数和自动选择出站网卡。", table: "Settings"))
            }
            kernel.ipv6 = false
        }
        let capture: CaptureMode? = switch input.target {
        case .localOnly, .tun: nil // TUN authority is never compiled into YAML.
        case .capture(let mode): mode
        }
        if let issue = settings.parameterIssues().first(where: { $0.blocks(capture) }) {
            throw CompilationDiagnostic("invalid_setting", String(localized: "请检查运行目标所需的设置。", table: "Runtime"), resource: String(describing: issue.id))
        }
        guard capture == .tun || proxy.hasListener, capture != .system || !settings.requiresMixedPort else {
            throw CompilationDiagnostic("listener_required", String(localized: "请启用当前运行目标所需的本地监听端口。", table: "Runtime"))
        }
        func port(_ item: ProxyPort) -> Node { Node(String(item.enabled ? item.port : 0)) }

        var fields: [String: Node] = [
            "mode": YAML.string("rule"),
            "mixed-port": port(proxy.mixedPort), "port": port(proxy.httpPort), "socks-port": port(proxy.socksPort),
            "allow-lan": boolean(proxy.allowLan), "bind-address": YAML.string(proxy.allowLan ? "*" : "127.0.0.1"),
            "ipv6": boolean(kernel.ipv6), "tcp-concurrent": boolean(kernel.tcpConcurrent),
            "unified-delay": boolean(kernel.unifiedDelay), "find-process-mode": YAML.string(kernel.processMode.rawValue),
            "disable-keep-alive": boolean(!kernel.keepAlive),
            "profile": YAML.map(["store-selected": boolean(false), "store-fake-ip": boolean(false)]),
            "tun": capture == .tun ? try tun(settings.tun, ipv6: kernel.ipv6) : YAML.map(["enable": boolean(false)])
        ]
        if proxy.hasListener, let id = proxy.credentialID {
            guard let (reference, login) = input.login, reference == id,
                  (try? ProxyLogin(username: login.username, password: login.password)) == login else {
                throw CompilationDiagnostic("authentication_required", String(localized: "无法验证本地监听凭据。", table: "Runtime"))
            }
            fields["authentication"] = strings([login.username + ":" + login.password])
        }
        if kernel.keepAlive {
            fields["keep-alive-idle"] = Node(String(kernel.keepAliveIdle))
            fields["keep-alive-interval"] = Node(String(kernel.keepAliveInterval))
        }
        if !kernel.interfaceName.isEmpty {
            guard kernel.interfaceName.utf8.count < 16,
                  kernel.interfaceName.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else {
                throw CompilationDiagnostic("invalid_interface", String(localized: "出站网卡名称无效。", table: "Runtime"))
            }
            fields["interface-name"] = YAML.string(kernel.interfaceName)
        }
        if (input.target.dailyTUN || input.dynamicTUN) && !kernel.sniffer.enabled {
            // Local-subnet resolvers and cached answers can bypass the TUN.
            // Supply rule evidence on common web ports without rewriting IPs.
            fields["sniffer"] = YAML.map([
                "enable": boolean(true), "override-destination": boolean(false),
                // The persistent listener must not sniff explicit loopback proxy clients.
                "skip-src-address": strings(["127.0.0.0/8", "::1/128"]),
                "sniff": YAML.map(["HTTP": YAML.map(["ports": strings(["80", "8080"])]),
                                   "TLS": YAML.map(["ports": strings(["443", "8443"])]),
                                   "QUIC": YAML.map(["ports": strings(["443"])])])
            ])
        } else if kernel.sniffer.enabled {
            let options = try kernel.validated(force: kernel.sniffer.forceDomains.joined(separator: "\n"),
                                               skip: kernel.sniffer.skipDomains.joined(separator: "\n"),
                                               preserving: kernel).sniffer
            var protocols: [String: Node] = [:]
            if options.http { protocols["HTTP"] = YAML.map([:]) }
            if options.tls { protocols["TLS"] = YAML.map([:]) }
            if options.quic { protocols["QUIC"] = YAML.map([:]) }
            fields["sniffer"] = YAML.map([
                "enable": boolean(true), "sniff": YAML.map(protocols),
                "override-destination": boolean(options.overrideDestination),
                "force-domain": strings(options.forceDomains), "skip-domain": strings(options.skipDomains)
            ])
        }
        return fields
    }

    private static func tun(_ options: TUNSettings, ipv6: Bool) throws -> Node {
        // v1.19.35 defaults to hijacking port 53 even if dns-hijack is omitted.
        guard options.dnsHijack == .disabled || options.dnsHijack == .automatic else {
            throw CompilationDiagnostic("dns_required", String(localized: "显式 DNS 劫持需要已准备的 DNS 方案。", table: "Runtime"))
        }
        guard options.ipv6 != .enabled || ipv6 else {
            throw CompilationDiagnostic("ipv6_conflict", String(localized: "TUN 要求 IPv6，但内核已关闭 IPv6。", table: "Runtime"))
        }
        var fields: [String: Node] = [
            "enable": boolean(true), "mtu": Node(String(options.mtu)),
            "auto-route": boolean(options.autoRoute), "auto-detect-interface": boolean(options.autoDetectInterface),
            "strict-route": boolean(options.autoRoute && options.strictRoute), "dns-hijack": strings([])
        ]
        if !options.device.isEmpty { fields["device"] = YAML.string(options.device) }
        if options.stack != .automatic { fields["stack"] = YAML.string(options.stack.rawValue) }
        if !ipv6 || options.ipv6 == .disabled { fields["inet6-address"] = strings([]) }
        if options.autoRoute {
            fields["route-address"] = strings(options.routeAddress)
            fields["route-exclude-address"] = strings(options.routeExcludeAddress)
        }
        return YAML.map(fields)
    }

    private static func boolean(_ value: Bool) -> Node { Node(String(value)) }
    private static func strings(_ values: [String]) -> Node { YAML.list(values.map(YAML.string)) }
}
