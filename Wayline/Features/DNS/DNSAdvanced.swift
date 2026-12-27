import SwiftUI
import WaylineDomain

extension DNSEditor {
    @ViewBuilder var advanced: some View {
        segments(String(localized: "高级设置"),$section,["保护与解析","VPN 与局域网","缓存与记录","TUN 与 Fake-IP"])
        switch section {
        case "VPN 与局域网": vpn.disabled(model.readOnly)
        case "缓存与记录": cache
        case "TUN 与 Fake-IP": tun.disabled(model.tunMode)
        default: protection
        }
    }

    var resetAction: AnyView? {
        guard case .advanced = panel, !model.readOnly, !(model.tunMode && section == "TUN 与 Fake-IP") else { return nil }
        return AnyView(Button(String(localized: "恢复本页默认值", table: "DNS"), systemImage: "arrow.counterclockwise") {
            reset()
        }.buttonStyle(.waylineGhost).controlSize(.small))
    }

    @ViewBuilder private var protection: some View {
        DialogSection {
            WaylineFormField(title: String(localized: "独立保护范围", table: "DNS"), inline: true) {
                segments(String(localized: "独立保护范围", table: "DNS"), $draft.scope, ["core","system"], dnsScopes)
                    .disabled(model.switchedOn || model.busy || model.tunMode)
            }
            if model.tunMode {
                hint(String(localized: "这里显示保存的偏好。TUN 使用真实 IP，遵循 IPv6 解析偏好，不受独立保护范围影响。", table: "DNS"))
            } else {
                hint(String(localized: "整个系统使用 macOS 的默认解析路径，无需开启 TUN。自带 DNS 的应用可能绕过。切换范围前请先关闭保护。", table: "DNS"))
            }
        }
        DialogSection(title: String(localized: "解析与回退", table: "DNS")) {
            let strategy = String(localized: "解析策略", table: "DNS")
            setting(strategy) {
                WaylinePicker(title: strategy, selection: $draft.strategy,
                              choices: ["smart","secure","custom"].map { ($0, dnsStrategies[$0] ?? $0) }, style: .compact)
            }
            Toggle(String(localized: "允许 IPv6 解析", table: "DNS"), isOn: $draft.ipv6).waylineSwitch(fillsWidth: true)
            serverPicker(String(localized: "解析失败时", table: "DNS"), $draft.fallback, empty: String(localized: "返回失败", table: "DNS"))
            plaintext
        }.disabled(model.readOnly)
        Button(String(localized: "查看 VPN 分域保护", table: "DNS"), systemImage: "checkmark.shield") {
            section = "VPN 与局域网"
        }.buttonStyle(.waylineGhost)
    }

    private func reset() {
        let base = DNSSettings()
        switch section {
        case "VPN 与局域网":
            draft.local = base.local
            // Never drop protected suffixes implicitly.
        case "缓存与记录":
            draft.capacity = base.capacity; draft.ttl = 0; draft.cache = true
            draft.retention = 0
        case "TUN 与 Fake-IP":
            draft.fake = false; draft.pool = base.pool; draft.persist = true; draft.exceptions = base.exceptions
        default:
            if !model.tunMode && !model.switchedOn { draft.scope = base.scope }
            draft.strategy = base.strategy; draft.ipv6 = true; draft.fallback = ""; draft.plaintext = false
        }
    }
    @ViewBuilder private var plaintext: some View {
        Toggle(String(localized: "允许使用已配置的普通 DNS（UDP / TCP）", table: "DNS"),isOn:$draft.plaintext).waylineSwitch(fillsWidth: true).disabled(draft.strategy == "secure")
        hint(String(localized: "全部加密模式会拒绝公网明文 DNS。内网专用 DNS 与引导查询独立处理。", table: "DNS"))
    }
    @ViewBuilder private var vpn: some View {
        DialogSection {
            HStack {
                Label { Text("内网域名保护", tableName: "DNS") } icon: { WaylineSectionIcon.protection }
                    .font(theme.fonts.section)
                Spacer()
                Button("重新检测", systemImage: "arrow.clockwise") { model.refresh() }
                    .buttonStyle(.waylineGhost).disabled(model.switchedOn || model.busy || model.preview)
            }
            let state = model.network
            if state.conflict { WaylineNotice(String(localized: "存在默认 DNS 冲突，Wayline 将暂停保护，保留系统原有设置。", table: "DNS")) }
            if state.zones.isEmpty { hint(String(localized: "未发现系统分域信息。若 OpenVPN 仅下发路由，请填写内网后缀和 VPN DNS。", table: "DNS")) }
            ForEach(state.zones.keys.sorted(),id:\.self) { key in
                WaylineInfoRow(key,value:state.zones[key]?.joined(separator:"、") ?? "")
            }
            let offline = draft.learned.filter { state.zones[$0] == nil }
            if !offline.isEmpty { hint(String(localized: "已记住的离线后缀（阻止外发）　", table: "DNS") + offline.joined(separator:"、")) }
            DialogField(title:String(localized: "内网后缀", table: "DNS"),text:$draft.protected,prompt:"corp.example  dev.example")
            DialogField(title:String(localized: "VPN 专用 DNS", table: "DNS"),text:$draft.vpnDNS,prompt:String(localized: "内网 DNS IP，多个用空格分隔", table: "DNS"))
            hint(String(localized: "保留系统分域和搜索域。手动地址仅在独立保护下通过 VPN 使用。TUN 收到受保护的查询时会阻止外发，不回退到公共 DNS。", table: "DNS"))
        }
        DialogSection {
            DialogField(title:String(localized: "局域网域名后缀", table: "DNS"),text:$draft.local,prompt:"home.arpa")
            hint(String(localized: "局域网域名使用当前网络 DNS。保留 .local 的 Bonjour 多播解析。", table: "DNS"))
        }
    }
    @ViewBuilder private var cache: some View {
        if model.operationFailed { WaylineNotice(model.operationFailureMessage, kind: .error) }
        DialogSection {
            HStack {
                Label { Text("DNS 缓存", tableName: "DNS") } icon: { WaylineSectionIcon.storage }
                    .font(theme.fonts.section)
                Spacer()
                Button(String(localized: "清空缓存", table: "DNS"),systemImage:"trash") { model.clear() }.buttonStyle(.waylineGhost).disabled(!model.canManageStatistics)
            }
            Toggle(String(localized: "启用缓存", table: "DNS"),isOn:$draft.cache).waylineSwitch(fillsWidth: true).disabled(model.readOnly)
            let capacity = max(1, draft.capacity)
            if model.unavailableStatistics {
                hint(String(localized: "TUN 会话统计暂不可用", table: "DNS"))
            } else if model.hasStatistics {
                HStack {
                    Text("已用 \(model.size) 条", tableName: "DNS").monospacedDigit()
                    Spacer()
                    Text("缓存命中率", tableName: "DNS")
                    Text(model.cacheHitRate).monospacedDigit().foregroundStyle(colors.accent)
                }.font(theme.fonts.compactBody).foregroundStyle(colors.muted)
                ProgressView(value: Double(min(model.size, capacity)), total: Double(capacity)).tint(colors.accent)
            }
            WaylineFormField(title: String(localized: "缓存容量", table: "DNS"), inline: true) {
                Spacer()
                WaylineNumberField(title: String(localized: "缓存容量", table: "DNS"), text: $draft.capacity.waylineDigits,
                                   bounds: 32...65536, unit: String(localized: "条", table: "DNS"), step: 256)
            }.disabled(model.readOnly)
            let ttls = [0,60,300,1800,3600]
            setting(String(localized: "过期策略", table: "DNS")) {
                WaylinePicker(title:String(localized: "过期策略", table: "DNS"),selection:$draft.ttl,choices:ttls.map { ($0,$0 == 0 ? String(localized: "遵循 DNS 记录 TTL", table: "DNS") : String(localized: "最多 \($0) 秒", table: "DNS")) }, style: .compact)
            }.disabled(model.readOnly)
            hint(String(localized: "切换网络、上游或规则后自动清空，避免沿用错误的解析结果。", table: "DNS"))
        }
        DialogSection {
            HStack {
                Label { Text("查询记录") } icon: { WaylineSectionIcon.clock }
                    .font(theme.fonts.section)
                Spacer()
                Button(String(localized: "清空记录", table: "DNS"),systemImage:"trash") { model.erase() }.buttonStyle(.waylineGhost).disabled(!model.canManageStatistics || model.currentRecords.isEmpty)
            }
            if model.unavailableStatistics {
                hint(String(localized: "TUN 会话查询记录暂不可用", table: "DNS"))
            } else {
                Toggle(String(localized: "记录 DNS 查询", table: "DNS"), isOn: Binding(
                    get: { model.settings.record }, set: { enabled in model.change { $0.record = enabled } }
                )).waylineSwitch(fillsWidth: true).disabled(model.readOnly || (model.tunMode && !model.canManageStatistics))
                hint(String(localized: "开关立即保存，适用于所有接管方式。关闭后清除查询记录。", table: "DNS"))
                if case .settings(let message) = model.notice { WaylineNotice(message, kind: .error) }
            }
            setting(String(localized: "保留时长", table: "DNS")) {
                WaylinePicker(title:String(localized: "保留时长", table: "DNS"),selection:$draft.retention,choices:[(0,String(localized: "仅本次会话")),(900,String(localized: "15 分钟")),(3600,String(localized: "1 小时")),(86400,String(localized: "24 小时"))], style: .compact)
            }.disabled(model.readOnly)
            if !model.unavailableStatistics {
                hint(String(localized: "已记录 \(model.currentRecords.count) 条。最多保留 2,000 条，域名和 IP 只在内存中，停止保护、关闭记录或退出时清除。", table: "DNS"))
            }
        }
    }
    @ViewBuilder private var tun: some View {
        WaylineNotice(String(localized: "TUN 目前仅支持真实 IP。Fake-IP 预设尚不可用，开启 TUN 前请关闭 Fake-IP。", table: "DNS"), kind: .info)
        DialogSection {
            Toggle(String(localized: "在 TUN 中使用 Fake-IP", table: "DNS"),isOn:$draft.fake).waylineSwitch(fillsWidth: true)
            let pool = String(localized: "IPv4 地址池", table: "DNS")
            setting(pool) { WaylineTextField(title: pool, text: $draft.pool) }
            Toggle(String(localized: "保留 Fake-IP 映射", table: "DNS"),isOn:$draft.persist).waylineSwitch(fillsWidth: true)
        }
        DialogSection(title: String(localized: "Fake-IP 例外", table: "DNS")) {
            hint(String(localized: "VPN 内网域名与局域网域名默认排除。", table: "DNS"))
            DialogField(title:String(localized: "自定义域名", table: "DNS"),text:$draft.exceptions,multiline:true)
        }
    }
    @ViewBuilder var policy: some View {
        segments(String(localized: "解析策略", table: "DNS"),$draft.strategy,["smart","secure","custom"],dnsStrategies)
        DialogSection(title: String(localized: "DNS 服务器分配", table: "DNS")) {
            pool(String(localized: "默认 DNS", table: "DNS"),$draft.primary)
            if draft.strategy == "smart" {
                pool(String(localized: "国内域名", table: "DNS"),$draft.domestic)
                serverPicker(String(localized: "其他域名", table: "DNS"),$draft.foreign,empty:String(localized: "跟随默认 DNS", table: "DNS"))
                if !draft.foreign.isEmpty {
                    Toggle(String(localized: "仅在主要代理出口可用时使用其他域名策略", table: "DNS"),isOn:$draft.foreignWhenConnected).waylineSwitch(fillsWidth: true)
                    hint(String(localized: "未启用主要出口时使用默认 DNS。命中分域规则的域名始终使用规则指定的出口。", table: "DNS"))
                }
                hint(String(localized: "国内域名包括 .cn 和部分常用站点，其余使用其他域名策略。", table: "DNS"))
            }
            if draft.strategy == "custom" { hint(String(localized: "仅按分域规则与默认 DNS 解析，跳过内置国内域名列表。", table: "DNS")) }
            serverPicker(String(localized: "直连出口", table: "DNS"), $draft.direct, empty: String(localized: "跟随默认 DNS", table: "DNS"))
            serverPicker(String(localized: "代理节点（仅直连）", table: "DNS"), $draft.node)
        }
        DialogSection(title: String(localized: "解析与回退", table: "DNS")) {
            DialogField(title:String(localized: "引导 DNS", table: "DNS"),text:$draft.bootstrap,prompt:String(localized: "IP 地址，用空格分隔", table: "DNS"))
            hint(String(localized: "若上游未填引导地址，会向这些 IP 明文查询上游主机名。", table: "DNS"))
            Toggle(String(localized: "多服务器并行查询", table: "DNS"),isOn:$draft.parallel).waylineSwitch(fillsWidth: true)
            serverPicker(String(localized: "备用 DNS", table: "DNS"),$draft.fallback,empty:String(localized: "返回失败", table: "DNS"))
            plaintext
        }
    }
    private func pool(_ title: String,_ binding: Binding<[String]>) -> some View {
        let names = labels
        let current = binding.wrappedValue.compactMap { names[$0] }.joined(separator: "、")
        return setting(title) {
            WaylinePickerMenu(style: .compact, fillsWidth: true) {
                ForEach(draft.servers) { s in
                    Toggle(s.name,isOn:Binding(get:{ binding.wrappedValue.contains(s.id) },set:{ value in
                        if value { binding.wrappedValue.append(s.id) }
                        else { binding.wrappedValue.removeAll { $0 == s.id } }
                    }))
                }
            } label: {
                if let first = binding.wrappedValue.first, let item = draft.server(first) { DNSServerIcon(server: item) }
                Text(current.isEmpty ? String(localized: "请选择") : current)
            }.accessibilityLabel(title).help(current)
        }
    }
}
