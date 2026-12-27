import SwiftUI
import UniformTypeIdentifiers
import WaylineDomain

struct NodeForm: View {
    @Environment(\.wayline) private var theme
    let document: SourceDocument
    let index: Int?
    let readOnly: Bool
    @Binding var values: [String: String]
    @Binding var automaticPort: Bool
    @Binding var options: NodeOptionDraft
    let selectProtocol: (String) -> Void
    var embedded = false
    var personal = false
    var serverPreferences: Binding<ServerPreferences>?

    @ViewState private var advanced = false
    @ViewState private var reality = false
    @ViewState private var showHeaders = false
    @ViewState private var dialerSearch = false
    @ViewState private var query = ""
    @ViewState private var dialerLimit = 12
    @ViewState private var tokenMode: Bool?
    @ViewState private var revealed = Set<String>()
    private var type: String { values["type"] ?? "" }
    private var settings: NodeSettings { NodeSettings(type) }
    private var tls: Bool { settings.secure(values) }
    private var token: Bool { tokenMode ?? !(values["token"] ?? "").isEmpty }
    private var network: String { values["network"] ?? "" }
    nonisolated static let protocolNames = ["trojan": "Trojan", "ss": "Shadowsocks", "vmess": "VMess", "vless": "VLESS",
                         "hysteria2": "Hysteria 2", "tuic": "TUIC", "socks5": "SOCKS5", "http": "HTTP", "anytls": "AnyTLS", "ssh": "SSH"]

    private var names: [String: String] { Self.protocolNames }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { next in
            if key == "port" { automaticPort = false }
            if key == "tls" && type == "http" && automaticPort {
                values["port"] = settings.defaultPort(tls: next == "true")
            }
            if key == "network" { showHeaders = false; revealed.removeAll() }
            if ["tls", "network", "plugin", "obfs", "udp-over-tcp", "tuic-auth"].contains(key) {
                var fields = values
                options.change(key, to: next, fields: &fields)
                values = fields
            } else { values[key] = next }
        })
    }

    private func detail(_ key: String, _ title: String, _ value: String, secret: Bool = false) -> some View {
        WaylineInfoRow(title) {
            Text(secret && !revealed.contains(key) ? "••••••" : value).textSelection(.enabled)
            if secret {
                Button {
                    if !revealed.insert(key).inserted { revealed.remove(key) }
                } label: {
                    Image(systemName: revealed.contains(key) ? "eye.slash" : "eye")
                }
                    .buttonStyle(.waylineIcon).controlSize(.small).accessibilityLabel((revealed.contains(key) ? String(localized: "隐藏") : String(localized: "显示")) + title)
            }
        }
    }

    private func issue(_ key: String) -> String? {
        guard settings.known else { return nil }
        if key == "port", !settings.validPort(values) {
            return String(localized: "端口范围为 1–65535", table: "Subscriptions")
        }
        if key == "server", let host = values[key], !host.isEmpty, !NodeSettings.validHost(host) {
            return String(localized: "请填写服务器域名或 IP 地址，不含协议、路径或端口。", table: "Subscriptions")
        }
        return nil
    }

    @ViewBuilder private func field(_ key: String, _ title: String, _ prompt: String = String(localized: "可选"),
                                    secret: Bool = false, multiline: Bool = false) -> some View {
        if readOnly {
            if let value = values[key], !value.isEmpty { detail(key, title, value, secret: secret || document.hidesName(value)) }
        } else {
            DialogField(title: title, text: binding(key), prompt: prompt, secret: secret, multiline: multiline,
                        numeric: ["port", "alterId", "hop-interval", "idle-session-check-interval",
                                  "idle-session-timeout", "min-idle-session"].contains(key), issue: issue(key))
        }
    }

    @ViewBuilder private func picker(_ key: String, _ title: String, _ options: [String],
                                     labels: [String: String] = ["": String(localized: "默认")]) -> some View {
        let current = values[key] ?? ""
        if readOnly {
            if !current.isEmpty { detail(key, title, labels[current] ?? current) }
        } else {
            DialogPicker(title: title, selection: binding(key), choices: options.contains(current) ? options : [current] + options,
                         labels: labels)
        }
    }

    @ViewBuilder private func flag(_ key: String, _ title: String, inline: Bool = false) -> some View {
        if readOnly {
            detail(key, title, NodeFlag(values[key]).localizedTitle)
        } else {
            Toggle(title, isOn: Binding(get: { values[key] == "true" }, set: { binding(key).wrappedValue = String($0) }))
                .waylineSwitch(.compact, fillsWidth: !inline)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.medium) {
            basic
            if settings.known {
                if type == "ssh" {
                    SSHAuthentication(values: $values, options: $options, readOnly: readOnly, personal: personal)
                } else { authentication }
                connection
                if tls { security }
                if !settings.networks.isEmpty { transport }
            } else {
                WaylineNotice(String(localized: "此协议没有专用表单，请在 YAML 中检查参数。", table: "Subscriptions"))
            }
            if settings.known || serverPreferences != nil {
                DialogDivider()
                WaylineDisclosureHeader(expanded: advanced, toggle: { advanced.toggle() }) {
                    Text("更多设置", tableName: "Subscriptions").fixedSize()
                    if let serverPreferences {
                        let summary = ServerPreferencesForm.summary(serverPreferences.wrappedValue)
                        Text(summary).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                            .frame(maxWidth: .infinity, alignment: .trailing).lineLimit(1).help(summary)
                    }
                }
                if advanced {
                    if let serverPreferences { ServerPreferencesForm(preferences: serverPreferences, embedded: true) }
                    if type == "http" { headers("headers") }
                    if tls { certificates }
                    if type == "ss" { shadowsocks }
                    if type == "hysteria2" { hysteria }
                    if type == "tuic" { tuic }
                    if settings.known { extra }
                }
            }
        }
    }

    private var hiddenName: Bool { document.hidesName(values["name"] ?? "") }

    private var basic: some View {
        DialogSection(title: String(localized: "连接信息", table: "Subscriptions"), icon: .network) {
            if readOnly {
                field("name", String(localized: "节点名称"), secret: hiddenName)
                detail("type", String(localized: "代理协议"), names[type] ?? String(localized: "未知"))
                field("server", String(localized: "服务器地址", table: "Subscriptions"), secret: true)
                field("port", String(localized: "端口"), secret: UInt16(values["port"] ?? "") == nil)
            } else {
                HStack(spacing: theme.metrics.medium) {
                    DialogField(title: String(localized: "名称"), text: binding("name"), prompt: String(localized: "为节点命名", table: "Subscriptions"), secret: hiddenName, autofocus: true)
                    DialogPicker(title: String(localized: "协议"), selection: Binding(get: { type }, set: { selectProtocol($0) }),
                                 choices: settings.known ? NodeSettings.protocols : [type] + NodeSettings.protocols, labels: settings.known ? names : names.merging([type: String(localized: "未知")]) { current, _ in current })
                        .frame(width: theme.metrics.standardControlWidth)
                }
                HStack(spacing: theme.metrics.medium) {
                    field("server", String(localized: "服务器地址", table: "Subscriptions"), String(localized: "主机名或 IP 地址", table: "Subscriptions"), secret: !personal)
                    field("port", String(localized: "端口"), settings.defaultPort(tls: tls)).frame(width: theme.metrics.standardControlWidth)
                }
            }
        }
    }

    @ViewBuilder private var authentication: some View {
        let optional = type == "http" || type == "socks5"
        let hasCredentials = ["username", "password", "token", "uuid", "cipher", "flow", "alterId"].contains { !(values[$0] ?? "").isEmpty }
        if !readOnly || hasCredentials {
            DialogSection(title: String(localized: "登录凭据", table: "Subscriptions"), icon: .credentials,
                          accessory: type == "tuic" && !readOnly ? AnyView(tuicMode) : nil) {
                if type == "tuic" && token {
                    field("token", "Token", String(localized: "输入令牌", table: "Subscriptions"), secret: true)
                } else if optional && !readOnly {
                    HStack(spacing: theme.metrics.medium) {
                        field("username", String(localized: "用户名（可选）", table: "Subscriptions"), secret: !personal)
                        field("password", String(localized: "密码（可选）", table: "Subscriptions"), String(localized: "输入密码", table: "Subscriptions"), secret: true)
                    }
                } else {
                    if optional { field("username", String(localized: "用户名（可选）", table: "Subscriptions"), secret: true) }
                    if settings.usesUUID || type == "tuic" { field("uuid", "UUID", String(localized: "用户 ID", table: "Subscriptions"), secret: true) }
                    if !settings.usesUUID { field("password", optional ? String(localized: "密码（可选）", table: "Subscriptions") : String(localized: "密码"), String(localized: "输入密码", table: "Subscriptions"), secret: true) }
                }
                if type == "vmess" && !readOnly {
                    HStack(alignment: .bottom, spacing: theme.metrics.medium) {
                        cipher
                        field("alterId", "Alter ID", "0").frame(width: theme.metrics.shortControlWidth)
                    }
                } else if type == "ss" || type == "vmess" {
                    cipher
                    if type == "vmess" { field("alterId", "Alter ID", "0") }
                }
                if type == "vless" { picker("flow", "Flow", ["", "xtls-rprx-vision"], labels: ["": String(localized: "无")]) }
            }
        }
    }

    private var tuicMode: some View {
        WaylineSegments(title: String(localized: "认证方式", table: "Subscriptions"), values: [false, true],
                        selection: Binding(get: { token }, set: { useToken in
            tokenMode = useToken
            binding("tuic-auth").wrappedValue = useToken ? "token" : "uuid"
        })) { $0 ? "Token" : String(localized: "UUID 与密码", table: "Subscriptions") }
        .frame(width: theme.metrics.wideControlWidth)
    }

    @ViewBuilder private var cipher: some View {
        let choices = type == "vmess" ? NodeSettings.vmessCiphers : NodeSettings.ssCiphers
        if readOnly { field("cipher", String(localized: "加密方式", table: "Subscriptions")) }
        else {
            HStack(alignment: .bottom) {
                field("cipher", String(localized: "加密方式", table: "Subscriptions"), String(localized: "输入或选择加密方式", table: "Subscriptions"))
                WaylineFilterMenu(title: String(localized: "常用算法", table: "Subscriptions")) {
                    ForEach(choices, id: \.self) { item in Button(item) { values["cipher"] = item } }
                }.fixedSize().frame(height: theme.metrics.fieldHeight)
            }
        }
    }

    private func connectionFlags(inline: Bool) -> some View {
        HStack(spacing: theme.metrics.section) {
            if settings.hasUDPOption { flag("udp", String(localized: "UDP 支持", table: "Subscriptions"), inline: inline) }
            if settings.optionalTLS {
                flag("tls", type == "http" ? String(localized: "启用 TLS（HTTPS 代理）", table: "Subscriptions") : String(localized: "启用 TLS", table: "Subscriptions"), inline: inline)
            }
        }
    }

    @ViewBuilder private var connection: some View {
        if settings.hasUDPOption || settings.optionalTLS || !settings.networks.isEmpty {
            let inline = !readOnly && !settings.networks.isEmpty
            DialogSection(title: String(localized: "连接设置", table: "Subscriptions"), icon: .connection,
                          accessory: inline ? AnyView(connectionFlags(inline: true)) : nil) {
                if !settings.networks.isEmpty {
                    picker("network", String(localized: "传输方式", table: "Subscriptions"), [""] + settings.networks,
                           labels: ["": String(localized: "默认（TCP）", table: "Subscriptions"), "tcp": "TCP", "ws": "WebSocket", "grpc": "gRPC",
                                    "h2": "HTTP/2", "http": "HTTP", "xhttp": "XHTTP"])
                }
                if !inline { connectionFlags(inline: false) }
            }
        }
    }

    private var security: some View {
        let skip = String(localized: "跳过证书验证", table: "Subscriptions")
        return DialogSection(title: String(localized: "TLS 设置", table: "Subscriptions"), icon: .tls,
                             accessory: readOnly ? nil : AnyView(flag("skip-cert-verify", skip, inline: true))) {
            if type != "socks5" {
                HStack(spacing: theme.metrics.medium) {
                    field(settings.serverName, String(localized: "服务器名称（SNI）", table: "Subscriptions"), String(localized: "默认使用服务器地址", table: "Subscriptions"))
                    if settings.clientFingerprint {
                        picker("client-fingerprint", String(localized: "TLS 客户端指纹", table: "Subscriptions"), [""] + NodeSettings.fingerprints)
                    }
                }
            }
            if readOnly { flag("skip-cert-verify", skip) }
            if values["skip-cert-verify"] == "true" { WaylineNotice(String(localized: "跳过验证会降低连接安全性。仅在明确了解风险时使用。", table: "Subscriptions")) }
            if settings.usesUUID {
                WaylineDisclosure(title: String(localized: "REALITY 设置", table: "Subscriptions"), expanded: $reality)
                if reality {
                    field("reality-opts.public-key", String(localized: "公钥"))
                    field("reality-opts.short-id", "Short ID", secret: true)
                }
            }
        }
    }

    private var certificates: some View {
        DialogSection(title: String(localized: "TLS 高级设置", table: "Subscriptions"), icon: .tls) {
            if type != "socks5" && type != "http" { field("alpn", "ALPN", String(localized: "如 h2, http/1.1", table: "Subscriptions"), multiline: true) }
            field("fingerprint", String(localized: "服务端证书指纹", table: "Subscriptions"), String(localized: "SHA-256，可选", table: "Subscriptions"))
            field("name-cert-verify", String(localized: "证书验证名称", table: "Subscriptions"))
        }
    }

    @ViewBuilder private var transport: some View {
        switch network {
        case "ws":
            DialogSection(title: String(localized: "WebSocket 设置", table: "Subscriptions"), icon: .network) {
                field("ws-opts.path", String(localized: "路径"), "/")
                headers("ws-opts.headers", title: String(localized: "Host 与请求头", table: "Subscriptions"))
            }
        case "grpc":
            DialogSection(title: String(localized: "gRPC 设置", table: "Subscriptions"), icon: .network) { field("grpc-opts.grpc-service-name", String(localized: "服务名称")) }
        case "h2":
            DialogSection(title: String(localized: "HTTP/2 设置", table: "Subscriptions"), icon: .network) {
                field("h2-opts.host", "Host", String(localized: "每行一个", table: "Subscriptions"), multiline: true)
                field("h2-opts.path", String(localized: "路径"), "/")
            }
        case "http":
            DialogSection(title: String(localized: "HTTP 设置", table: "Subscriptions"), icon: .network) {
                field("http-opts.method", String(localized: "请求方法", table: "Subscriptions"), "GET")
                field("http-opts.path", String(localized: "路径"), String(localized: "每行一个", table: "Subscriptions"), multiline: true)
                headers("http-opts.headers")
            }
        case "xhttp":
            DialogSection(title: String(localized: "XHTTP 设置", table: "Subscriptions"), icon: .network) {
                field("xhttp-opts.host", "Host")
                field("xhttp-opts.path", String(localized: "路径"), "/")
                picker("xhttp-opts.mode", String(localized: "模式"), ["", "auto", "packet-up", "stream-up", "stream-one"])
                headers("xhttp-opts.headers")
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func headers(_ key: String, title: String = String(localized: "自定义请求头", table: "Subscriptions")) -> some View {
        let items = NodeHeader.rows(values[key] ?? "")
        if !readOnly || !items.isEmpty {
            WaylineDisclosure(title: title + "（\(items.count)）", expanded: $showHeaders)
            if showHeaders {
                if readOnly {
                    ForEach(items.indices, id: \.self) { i in
                        detail("\(key).\(i)", items[i].name, items[i].value, secret: true)
                    }
                } else {
                    HeaderFields(rows: items, field: binding(key)).id(key)
                }
            }
        }
    }

    private var shadowsocks: some View {
        DialogSection(title: String(localized: "Shadowsocks 设置", table: "Subscriptions"), icon: .options) {
            flag("udp-over-tcp", "UDP over TCP")
            if values["udp-over-tcp"] == "true" { picker("udp-over-tcp-version", String(localized: "封装版本", table: "Subscriptions"), ["", "1", "2"]) }
            picker("plugin", String(localized: "插件", table: "Subscriptions"), [""] + NodeSettings.plugins,
                   labels: ["": String(localized: "无")])
            switch values["plugin"] {
            case "obfs":
                picker("plugin-opts.mode", String(localized: "混淆模式", table: "Subscriptions"), ["http", "tls"])
                field("plugin-opts.host", "Host")
            case "v2ray-plugin":
                field("plugin-opts.host", "Host")
                field("plugin-opts.path", String(localized: "路径"), "/")
                flag("plugin-opts.tls", String(localized: "启用插件 TLS", table: "Subscriptions"))
                flag("plugin-opts.mux", String(localized: "多路复用", table: "Subscriptions"))
                if values["plugin-opts.tls"] == "true" {
                    flag("plugin-opts.skip-cert-verify", String(localized: "跳过证书验证", table: "Subscriptions"))
                    if values["plugin-opts.skip-cert-verify"] == "true" { WaylineNotice(String(localized: "跳过验证会降低插件连接的安全性。", table: "Subscriptions")) }
                }
            case "", nil: EmptyView()
            default: Text("请在 YAML 编辑中配置此插件的专有参数。", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
            }
        }
    }

    private var hysteria: some View {
        DialogSection(title: String(localized: "Hysteria 2 设置", table: "Subscriptions"), icon: .options) {
            HStack { field("up", String(localized: "上传带宽", table: "Subscriptions"), String(localized: "如 20 Mbps", table: "Subscriptions")); field("down", String(localized: "下载带宽", table: "Subscriptions"), String(localized: "如 100 Mbps", table: "Subscriptions")) }
            picker("obfs", String(localized: "混淆方式", table: "Subscriptions"), [""] + NodeSettings.obfuscation, labels: ["": String(localized: "无")])
            if !(values["obfs"] ?? "").isEmpty { field("obfs-password", String(localized: "混淆密码", table: "Subscriptions"), secret: true) }
            field("ports", String(localized: "跳跃端口", table: "Subscriptions"), String(localized: "如 443,8000-9000", table: "Subscriptions"))
            if !(values["ports"] ?? "").isEmpty {
                Text("启用端口跳跃后，使用此范围代替连接信息中的端口。", tableName: "Subscriptions")
                    .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            }
            field("hop-interval", String(localized: "端口跳跃间隔（秒）", table: "Subscriptions"), String(localized: "如 30", table: "Subscriptions"))
        }
    }

    private var tuic: some View {
        DialogSection(title: String(localized: "TUIC 设置", table: "Subscriptions"), icon: .options) {
            picker("congestion-controller", String(localized: "拥塞控制", table: "Subscriptions"), [""] + NodeSettings.congestion)
            picker("udp-relay-mode", String(localized: "UDP 转发模式", table: "Subscriptions"), [""] + NodeSettings.relay)
            flag("reduce-rtt", "Reduce RTT")
            flag("disable-sni", String(localized: "禁用 SNI", table: "Subscriptions"))
        }
    }

    private var extra: some View {
        DialogSection(title: String(localized: "高级设置"), icon: .advanced) {
            if settings.usesUUID { picker("packet-encoding", String(localized: "数据包编码", table: "Subscriptions"), ["", "packetaddr", "xudp"]) }
            if type == "anytls" {
                field("idle-session-check-interval", String(localized: "空闲会话检查间隔（秒）", table: "Subscriptions"))
                field("idle-session-timeout", String(localized: "空闲会话超时（秒）", table: "Subscriptions"))
                field("min-idle-session", String(localized: "最小空闲会话数", table: "Subscriptions"))
            }
            if !personal { dialer }
            picker("ip-version", String(localized: "IP 版本偏好", table: "Subscriptions"), ["", "dual", "ipv4", "ipv6", "ipv4-prefer", "ipv6-prefer"],
                   labels: ["": String(localized: "默认"), "dual": String(localized: "双栈", table: "Subscriptions"), "ipv4": String(localized: "仅 IPv4", table: "Subscriptions"), "ipv6": String(localized: "仅 IPv6", table: "Subscriptions"),
                            "ipv4-prefer": String(localized: "优先 IPv4", table: "Subscriptions"), "ipv6-prefer": String(localized: "优先 IPv6", table: "Subscriptions")])
            flag("tfo", "TCP Fast Open")
            flag("mptcp", "Multipath TCP")
        }
    }

    @ViewBuilder private var dialer: some View {
        if readOnly { field("dialer-proxy", String(localized: "拨号代理", table: "Subscriptions")) }
        else {
            WaylineDisclosure(title: String(localized: "拨号代理 · ", table: "Subscriptions") + (values["dialer-proxy"].flatMap { $0.isEmpty ? nil : (document.hidesName($0) ? "••••" : $0) } ?? String(localized: "无")),
                             expanded: $dialerSearch)
            if dialerSearch {
                WaylineSearchField(title: String(localized: "搜索节点或策略组", table: "Subscriptions"), query: $query).onChange(of: query) { dialerLimit = 12 }
                Button("无") { values["dialer-proxy"] = ""; dialerSearch = false }
                    .buttonStyle(.waylineGhost).controlSize(.small)
                let matches = document.dialerChoices(excluding: index, name: embedded ? nil : values["name"], query: query)
                ForEach([ResourceKind.groups, .nodes], id: \.self) { kind in
                    let rows = matches[kind] ?? []
                    if !rows.isEmpty {
                        Text("\(kind.tab.localizedTitle)（\(rows.count)）", tableName: "Subscriptions").font(theme.fonts.label)
                        ForEach(rows.prefix(dialerLimit)) { row in
                            Button {
                                values["dialer-proxy"] = row.title
                                dialerSearch = false
                            } label: {
                                HStack {
                                    if kind == .nodes { MemberLabel.sourceNode(row.title) }
                                    else { Text(verbatim: row.title).lineLimit(1).truncationMode(.middle) }
                                    Spacer()
                                    Text(row.displayType(kind)).foregroundStyle(theme.colors.muted)
                                }.frame(minHeight: theme.metrics.list.compact)
                            }.buttonStyle(.waylineRow)
                                .waylineListRow(.compact, selected: values["dialer-proxy"] == row.title,
                                                radius: theme.metrics.iconRadius)
                        }
                    }
                }
                if matches.values.contains(where: { $0.count > dialerLimit }) {
                    Button(String(localized: "显示更多结果…", table: "Subscriptions")) { dialerLimit += 24 }.buttonStyle(.waylineGhost).controlSize(.small)
                }
                if matches.values.allSatisfy(\.isEmpty) {
                    WaylineEmptyState(title: String(localized: "没有匹配项"), size: .compact, reset: query.isEmpty ? nil : .init(searchOnly: true) { query = "" })
                }
            }
        }
    }
}

struct SSHKeyStorageNotice: View {
    @Environment(\.wayline) private var theme

    var body: some View {
        Label(String(localized: "私钥保存在本机，建议加密备份", table: "Subscriptions"), systemImage: "lock")
            .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
            .help(String(localized: "私钥和口令随配置明文保存在本机。备份时建议启用加密。", table: "Subscriptions"))
    }
}

private struct SSHAuthentication: View {
    @Environment(\.wayline) private var theme
    @Binding var values: [String: String]
    @Binding var options: NodeOptionDraft
    let readOnly: Bool
    let personal: Bool
    @FocusState private var hostFocused: Bool
    @ViewState private var rejectedPrivateKey = false
    @ViewState private var keyMode: Bool?
    @ViewState private var importing = false
    @Environment(\.waylineNotify) private var notify

    private var hasKey: Bool { !(values["private-key"] ?? "").isEmpty }
    private func field(_ name: String) -> Binding<String> {
        Binding(get: { values[name] ?? "" }, set: { values[name] = $0 })
    }

    private var hostKeys: Binding<String> {
        Binding(get: { values["host-key"] ?? "" }, set: { text in
            rejectedPrivateKey = SSHKey.isInline(text)
            if !rejectedPrivateKey { values["host-key"] = text }
        })
    }

    private var method: some View {
        WaylineSegments(title: String(localized: "认证方式", table: "Subscriptions"), values: [false, true],
                        selection: Binding(get: { keyMode ?? hasKey }, set: { useKey in
            keyMode = useKey
            var fields = values
            options.change("ssh-auth", to: useKey ? "key" : "password", fields: &fields)
            values = fields
        })) { $0 ? String(localized: "私钥", table: "Subscriptions") : String(localized: "密码") }
        .frame(width: 160)
    }

    var body: some View {
        DialogSection(title: String(localized: "登录凭据", table: "Subscriptions"), icon: .credentials,
                      accessory: readOnly ? nil : AnyView(method)) {
            if readOnly {
                WaylineInfoRow(String(localized: "用户名")) { Text(verbatim: "••••••") }
                WaylineInfoRow(String(localized: "认证方式", table: "Subscriptions")) {
                    Text(hasKey ? String(localized: "私钥", table: "Subscriptions") : String(localized: "密码"))
                }
            } else {
                HStack(spacing: theme.metrics.medium) {
                    DialogField(title: String(localized: "用户名"), text: field("username"), prompt: String(localized: "用户名"), secret: !personal)
                    if keyMode ?? hasKey {
                        DialogField(title: String(localized: "私钥口令", table: "Subscriptions"), text: field("private-key-passphrase"),
                                    prompt: String(localized: "可选"), secret: true)
                    } else {
                        DialogField(title: String(localized: "密码"), text: field("password"),
                                    prompt: String(localized: "输入密码", table: "Subscriptions"), secret: true)
                    }
                }
                if keyMode ?? hasKey { privateKey }
            }
        }
        DialogSection(title: String(localized: "服务器身份", table: "Subscriptions"), icon: .identity,
                      help: String(localized: "填写服务器的 OpenSSH 主机公钥，每行一条。请勿填入登录私钥或指纹。", table: "Subscriptions")) {
            let keys = (values["host-key"] ?? "").split(whereSeparator: \.isNewline)
            let fingerprints = keys.compactMap { SSHKey.fingerprint(String($0)) }
            let issue = rejectedPrivateKey
                ? String(localized: "填写服务器的 OpenSSH 主机公钥，每行一条。请勿填入登录私钥或指纹。", table: "Subscriptions")
                : fingerprints.count < keys.count
                    ? String(localized: "请填写可信的 SSH 服务器公钥，包含密钥类型和公钥正文。", table: "Subscriptions") : nil
            if !readOnly {
                VStack(alignment: .leading, spacing: theme.metrics.formLabelGap) {
                    WaylineField(focused: hostFocused, trailingInset: theme.metrics.fieldActionGap, issue: issue) {
                        TextField(String(localized: "粘贴服务器主机公钥", table: "Subscriptions"), text: hostKeys, axis: .vertical)
                            .lineLimit(1...4).padding(.vertical, 5).focused($hostFocused)
                            .accessibilityLabel(String(localized: "主机公钥", table: "Subscriptions"))
                        HStack(spacing: theme.metrics.fieldActionGap) {
                            Divider().frame(height: theme.metrics.large)
                            Button(String(localized: "粘贴", table: "Subscriptions")) {
                                if let key = NSPasteboard.general.string(forType: .string), !key.isEmpty {
                                    hostKeys.wrappedValue = key
                                }
                                hostFocused = true
                            }.buttonStyle(.waylineGhost).controlSize(.small)
                                .accessibilityLabel(String(localized: "粘贴服务器主机公钥", table: "Subscriptions"))
                        }
                    }
                    Text("请从可信渠道获取公钥，粘贴后核对指纹。", tableName: "Subscriptions")
                        .font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
            } else if let issue {
                WaylineNotice(issue)
            }
            ForEach(fingerprints.indices, id: \.self) { i in
                Text(verbatim: fingerprints[i]).font(theme.fonts.caption.monospaced()).textSelection(.enabled)
            }
            if readOnly && keys.isEmpty {
                WaylineNotice(String(localized: "未配置 SSH 主机公钥。", table: "Subscriptions"))
            }
        }
    }

    private var privateKey: some View {
        VStack(alignment: .leading, spacing: theme.metrics.small) {
            HStack(spacing: theme.metrics.fieldActionGap) {
                Label(hasKey ? String(localized: "已导入私钥", table: "Subscriptions") : String(localized: "未载入私钥", table: "Subscriptions"),
                      systemImage: "doc").font(theme.fonts.input)
                Spacer()
                Divider().frame(height: theme.metrics.large)
                Button(String(localized: "粘贴", table: "Subscriptions")) {
                    loadKey(NSPasteboard.general.string(forType: .string))
                }.accessibilityLabel(String(localized: "粘贴私钥", table: "Subscriptions"))
                Divider().frame(height: theme.metrics.large)
                Button(String(localized: "选择文件…", table: "Subscriptions")) { importing = true }
            }
            .buttonStyle(.waylineGhost).controlSize(.small)
            .padding(.leading, theme.metrics.fieldInset)
            .padding(.trailing, theme.metrics.fieldActionGap)
            .frame(minHeight: theme.metrics.fieldHeight + 4)
            .overlay(RoundedRectangle(cornerRadius: theme.metrics.fieldRadius)
                .strokeBorder(theme.materials.dialogBorder).allowsHitTesting(false))
            if !personal { SSHKeyStorageNotice() }
        }.fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                loadKey(try String(contentsOf: url, encoding: .utf8))
            } catch {
                notify(String(localized: "无法读取私钥文件，请选择 UTF-8 文本文件。", table: "Subscriptions"), .error)
            }
        }
    }

    private func loadKey(_ text: String?) {
        guard let text, SSHKey.isInline(text) else {
            notify(String(localized: "请导入或粘贴完整的 SSH 私钥正文，不能使用文件路径。", table: "Subscriptions"), .error)
            return
        }
        values["private-key"] = text
    }
}
