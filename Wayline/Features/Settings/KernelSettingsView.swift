import SwiftUI
import WaylineDomain
import WaylineApplication

enum KernelSection: String, CaseIterable {
    case connection = "连接", sniffing = "流量识别", testing = "测速", geography = "地理数据库", management = "管理"
}

struct KernelSettingsView: View {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    @Environment(SettingsFeedback.self) private var feedback
    @Bindable var editor: KernelEditor
    let model: OverviewModel
    @FocusState private var focusedStep: SettingID?
    @ViewState private var section = KernelSection.connection
    @ViewState private var preview = false
    @ViewState private var check = false
    @ViewState private var checkMessage: String?
    @ViewState private var measuring = false
    @ViewState private var result = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                HStack {
                    Text("内核设置").font(theme.fonts.pageTitle)
                    Spacer()
                    SettingsDefaultsButton(
                        field: .kernelDefaults, isDefault: editor.isDefault,
                        detail: String(localized: "将恢复全部内核分类的参数，包括自定义地址和列表。保存后应用到本地代理。", table: "Settings"),
                        overwrite: editor.changed ? String(localized: "所有内核分类中尚未保存的修改将被覆盖。", table: "Settings") : nil
                    ) {
                        focusedStep = nil
                        editor.load(KernelSettings())
                    }
                }
                WaylineSegments(title: String(localized: "内核分类", table: "Settings"), values: KernelSection.allCases, selection: $section) { $0.localizedTitle }
            }.padding(.horizontal, 20).padding(.top, 20)
            WaylineScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                    switch section {
                    case .connection: connection
                    case .sniffing: identification
                    case .testing: testing
                    case .geography: geography
                    case .management: management
                    }
                }.padding(20)
            }.id(section)
            if feedback.presentation.changed.contains(.core) || feedback.presentation.changed.count > 1 { actions }
        }
        .font(theme.fonts.body)
        .onChange(of: section) { focusedStep = nil }
        .onChange(of: editor.draft.keepAlive) { _, enabled in
            if !enabled && (focusedStep == .idle || focusedStep == .interval) { focusedStep = nil }
        }
        .onChange(of: editor.draft.speedTest.automatic) { _, enabled in
            if !enabled && focusedStep == .testInterval { focusedStep = nil }
        }
        .onChange(of: editor.store.settings.kernel) { focusedStep = nil }
        .onChange(of: location, initial: true) { _, destination in
            guard let destination, let match = KernelSection(rawValue: destination.item.group) else { return }
            section = match
        }
        .alert(checkMessage == nil ? String(localized: "本地参数检查通过", table: "Settings") : String(localized: "请检查内核参数", table: "Settings"), isPresented: $check) {
            Button("好") {}
        } message: { Text(checkMessage ?? String(localized: "已检查当前表单的格式和选项组合，未执行 \(model.core.descriptor.name) 校验或网络请求。", table: "Settings")) }
        .sheet(isPresented: $preview) {
            FrostDialog(size: .standard, title: String(localized: "已保存的内核设置", table: "Settings"),
                        subtitle: String(localized: "地址和域名已隐藏。仅展示本地参数，尚未生成运行配置。", table: "Settings"),
                        symbol: "cpu", primary: String(localized: "完成"), submit: { preview = false }) {
                DialogSection {
                    Text(editor.store.settings.kernel.redactedPreview)
                        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var actions: some View {
        DraftActions(page: .core, discard: {
            focusedStep = nil
            editor.load(editor.store.settings.kernel)
        }) {
            focusedStep = nil
            feedback.saveCurrent(.core)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(theme.fonts.compactBody).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View {
        WaylineSettingsRow(title: title) {
            Toggle(title, isOn: value).waylineSwitch()
        }
    }

    @ViewBuilder
    private func timing(_ timing: KernelSettings.Timing, _ unit: String) -> some View {
        let field = timing.field
        let title = SettingItem[field].title
        let bounds = timing.bounds
        if editor.shows(timing, editing: focusedStep == field) {
            VStack(alignment: .leading, spacing: 6) {
                step(field, title, $editor.draft[dynamicMember: timing.key], bounds, unit)
                if let value = editor.repairValue(for: timing) {
                    HStack(spacing: 8) {
                        Label(String(localized: "请输入 \(String(bounds.lowerBound))–\(String(bounds.upperBound)) 之间的整数。", table: "Settings"), systemImage: "xmark.circle.fill")
                            .foregroundStyle(theme.colors.error)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(String(localized: "恢复为 \(String(value)) \(unit)", table: "Settings")) {
                            focusedStep = nil
                            editor.repair(timing)
                        }.fixedSize().accessibilityLabel(String(localized: "将\(title)恢复为 \(String(value)) \(unit)", table: "Settings"))
                            .buttonStyle(.waylineGhost).controlSize(.small)
                    }.font(theme.fonts.compactBody)
                }
            }.setting(field)
        }
    }

    private func step(_ field: SettingID, _ title: String, _ value: Binding<Int>,
                      _ bounds: ClosedRange<Int>, _ unit: String) -> some View {
        WaylineSettingsRow(title: title) {
            WaylineNumberField(title: title, text: value.waylineDigits, bounds: bounds, unit: unit,
                               stepped: { focusedStep = nil })
                .focused($focusedStep, equals: field)
                .onSubmit { focusedStep = nil }
        }
    }

    private func picker<T: Hashable>(_ title: String, _ selection: Binding<T>, _ choices: [(T, String)]) -> some View {
        WaylineSettingsRow(title: title, width: .standard) {
            WaylinePicker(title: title, selection: selection, choices: choices, style: .compact)
        }
    }

    private var interfaces: [(String, String)] {
        let name = editor.draft.interfaceName
        var choices = [("", String(localized: "自动选择"))]
        if !name.isEmpty && !editor.interfaces.contains(name) {
            choices.append((name, name + (editor.interfaceNames == nil ? String(localized: "（未确认）", table: "Settings") : String(localized: "（未找到）", table: "Settings"))))
        }
        return choices + editor.interfaces.map { ($0, $0) }
    }

    private var connection: some View {
        Group {
            WaylineSettingsSection(String(localized: "连接行为", table: "Settings"), symbol: "network") {
                toggle(String(localized: "启用 IPv6", table: "Settings"), $editor.draft.ipv6).setting(.connection)
                InlineCheck(.ipv6, page: .core, link: .ipv6)
                toggle(String(localized: "TCP 并发连接", table: "Settings"), $editor.draft.tcpConcurrent).setting(.tcp)
                toggle(String(localized: "统一延迟计算", table: "Settings"), $editor.draft.unifiedDelay).setting(.delay)
                Divider()
                picker(String(localized: "出口网卡"), $editor.draft.interfaceName, interfaces).setting(.interface)
                HStack {
                    note(String(localized: "指定出口网卡前，请确认它在当前网络下可用。", table: "Settings"))
                    Spacer()
                    Button(String(localized: "刷新网卡", table: "Settings"), systemImage: "arrow.clockwise") { editor.refresh() }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }
                InlineCheck(.interface, page: .core)
                InlineCheck(.detection, page: .core, link: .routing)
                picker(String(localized: "全局客户端指纹", table: "Settings"), $editor.draft.fingerprint, KernelSettings.Fingerprint.allCases.map {
                    ($0, $0 == .automatic ? String(localized: "内核默认") : $0.rawValue)
                }).setting(.fingerprint)
            }
            WaylineSettingsSection(String(localized: "TCP 连接保活", table: "Settings"), symbol: "waveform.path.ecg") {
                toggle(String(localized: "启用连接保活", table: "Settings"), $editor.draft.keepAlive).setting(.keepAlive)
                timing(.idle, String(localized: "秒"))
                timing(.interval, String(localized: "秒"))
            }
            note(String(localized: "当前仅保存连接参数，尚未应用到实际代理连接。", table: "Settings"))
        }
    }

    private var identification: some View {
        Group {
            WaylineSettingsSection(String(localized: "进程识别", table: "Settings"), symbol: "app.connected.to.app.below.fill") {
                picker(String(localized: "进程查找模式", table: "Settings"), $editor.draft.processMode,
                       [(.strict, String(localized: "自动（按需）", table: "Settings")), (.always, String(localized: "始终", table: "Settings")), (.off, String(localized: "关闭"))]).setting(.process)
                note(String(localized: "默认始终尝试识别新连接的进程。选择自动时，仅在分流规则需要时查找进程。", table: "Settings"))
                if editor.draft.processMode == .off {
                    Text("关闭进程查找后，依赖进程名称或路径的应用规则可能无法匹配。", tableName: "Settings")
                        .foregroundStyle(theme.colors.warning).fixedSize(horizontal: false, vertical: true)
                }
            }
            WaylineSettingsSection(String(localized: "域名嗅探", table: "Settings"), symbol: "magnifyingglass") {
                toggle(String(localized: "启用域名嗅探", table: "Settings"), $editor.draft.sniffer.enabled).setting(.sniffer)
                note(String(localized: "域名嗅探用于识别分流目标。", table: "Settings"))
                if editor.draft.sniffer.enabled {
                    HStack(spacing: 20) {
                        Toggle("HTTP", isOn: $editor.draft.sniffer.http).waylineCheckbox()
                        Toggle("TLS", isOn: $editor.draft.sniffer.tls).waylineCheckbox()
                        Toggle("QUIC", isOn: $editor.draft.sniffer.quic).waylineCheckbox()
                    }.padding(.top, theme.metrics.small).setting(.protocols)
                    toggle(String(localized: "使用嗅探结果覆盖目标地址", table: "Settings"), $editor.draft.sniffer.overrideDestination).setting(.override)
                }
                Divider()
                note(String(localized: "每行一个域名，支持 *.example.org 和 +.example.org。关闭嗅探仍会保留列表。", table: "Settings")).padding(.top, theme.metrics.small)
                domainList(String(localized: "强制嗅探"), $editor.force).setting(.force)
                domainList(String(localized: "跳过嗅探"), $editor.skip).setting(.skip)
            }
        }
    }

    private func domainList(_ title: String, _ text: Binding<String>) -> some View {
        WaylineFormField(title: title) {
            WaylineCodeEditor(title: title, text: text).frame(height: 84)
        }.padding(.top, theme.metrics.medium)
    }

    private var testing: some View {
        Group {
            WaylineSettingsSection(String(localized: "延迟测试", table: "Settings"), symbol: "speedometer") {
                WaylineFormField(title: String(localized: "测速地址"), help: String(localized: "请使用不含凭据、查询参数和片段的 HTTP(S) 地址。", table: "Settings")) {
                    WaylineTextField(title: String(localized: "测速地址"), text: $editor.draft.speedTest.url,
                                     invalid: feedback.presentation.failure(for: .core)?.field == .url)
                }.padding(.top, theme.metrics.medium).setting(.url)
                step(.timeout, String(localized: "超时时间"), $editor.draft.speedTest.timeout, 1...60, String(localized: "秒")).setting(.timeout)
                step(.concurrency, String(localized: "并发测速数量"), $editor.draft.speedTest.concurrency, KernelSettings.SpeedTest.concurrencyRange, String(localized: "个", table: "Settings")).setting(.concurrency)
                picker(String(localized: "测速范围", table: "Settings"), $editor.draft.speedTest.scope,
                       [(.profile, String(localized: "当前配置已选节点", table: "Settings")), (.all, String(localized: "全部节点")), (.favorites, String(localized: "收藏节点"))]).setting(.scope)
                HStack {
                    Button("测速") { Task { await measure() } }
                        .buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(measuring)
                    .disabled(feedback.presentation.rows(for: .core).contains { $0.id == .kernel && $0.level == .error })
                    note(result.isEmpty ? String(localized: "仅测试已加载的节点。使用生效的测速地址，仅支持默认地址、Cloudflare 或回环 HTTP。", table: "Settings") : result)
                }.setting(.measure)
            }
            WaylineSettingsSection(String(localized: "自动测速", table: "Settings"), symbol: "clock") {
                toggle(String(localized: "定时测速", table: "Settings"), $editor.draft.speedTest.automatic).setting(.automatic)
                timing(.testInterval, String(localized: "分钟"))
                toggle(String(localized: "启动后测速", table: "Settings"), $editor.draft.speedTest.onLaunch).setting(.launch)
                toggle(String(localized: "网络变化后重新测速", table: "Settings"), $editor.draft.speedTest.onNetworkChange).setting(.network)
                note(String(localized: "自动测速仅保存偏好，不覆盖策略组的健康检查设置。", table: "Settings"))
            }
            WaylineSettingsSection(String(localized: "延迟颜色阈值", table: "Settings"), symbol: "paintpalette") {
                step(.fast, String(localized: "低延迟上限"), $editor.draft.speedTest.fastMilliseconds, 1...9999, "ms").setting(.fast)
                step(.slow, String(localized: "高延迟下限"), $editor.draft.speedTest.slowMilliseconds, 2...10000, "ms").setting(.slow)
                note(String(localized: "保存后应用于菜单栏、代理和我的代理。低延迟为绿色，中间区间为橙色，高延迟、超时和失败为红色。", table: "Settings"))
            }
        }
    }

    private func measure() async {
        measuring = true
        defer { measuring = false }
        let test = editor.draft.speedTest
        let proxies = model.proxies
        let selected = Set(proxies.groups.compactMap { proxies.resolved($0.id)?.node?.id })
        let pool = model.local == nil ? model.nodes.nodes : proxies.groups.flatMap { $0.members.compactMap(\.node) }
        var seen = Set<String>()
        let targets = pool.filter { seen.insert($0.id).inserted }.filter { node in
            switch test.scope {
            case .profile: selected.contains(node.id)
            case .all: true
            case .favorites: model.nodes.favorites.contains(node.id)
            }
        }
        guard !targets.isEmpty else { result = String(localized: "所选范围内没有节点。", table: "Settings"); return }
        do {
            let count = try await model.nodes.measure(targets, concurrency: test.concurrency)
            result = String(localized: "已测 \(targets.count) 个节点，\(count) 个可用，\(targets.count - count) 个超时或失败。", table: "Settings")
        } catch { result = String(localized: "测速未完成，请检查运行状态和节点是否已加载。") }
    }

    private var geography: some View {
        let geo = model.geography
        let saved = editor.store.settings.kernel.geo
        let legacy = [saved.geoIP, saved.geoSite, saved.mmdb, saved.asn].contains { !$0.isEmpty }
        let address = location.map { [.geoIP, .geoSite, .mmdb, .asn].contains($0.field) } ?? false
        return Group {
            WaylineSettingsSection(String(localized: "GeoIP 国家数据库", table: "Settings"), symbol: "globe.asia.australia.fill", actions: {
                let state: WaylineStatus = if geo == nil { .init(String(localized: "隔离环境", table: "Settings"), .neutral) }
                    else if geo?.loaded != true { .init(String(localized: "正在读取…", table: "Settings"), .progress) }
                    else if geo?.status != nil { .init(String(localized: "已就绪"), .success) }
                    else { .init(String(localized: "不可用"), .error) }
                WaylineStatusBadge(state, style: .inline, marker: .symbol)
            }) {
                if let status = geo?.status {
                    WaylineSettingsRow(title: String(localized: "数据来源", table: "Settings")) {
                        switch status.source {
                        case .bundled: Text("内置版本 · DB-IP.com", tableName: "Settings").foregroundStyle(theme.colors.muted)
                        case .cached: Text("在线更新 · MetaCubeX", tableName: "Settings").foregroundStyle(theme.colors.muted)
                        case .previous: Text("上一可用版本 · MetaCubeX", tableName: "Settings").foregroundStyle(theme.colors.muted)
                        }
                    }
                    if let date = status.release {
                        WaylineSettingsRow(title: String(localized: "数据版本", table: "Settings")) {
                            Text(date.formatted(.iso8601.year().month().day())).foregroundStyle(theme.colors.muted)
                        }
                    } else if let date = status.checked {
                        WaylineSettingsRow(title: String(localized: "上次检查", table: "Settings")) {
                            Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(theme.colors.muted)
                        }
                    }
                    Divider()
                }
                toggle(String(localized: "自动更新"), $editor.draft.geo.autoUpdate).setting(.geoUpdate)
                geoInterval.setting(.geoInterval)
                Divider()
                HStack(spacing: 12) {
                    note(geo?.message ?? String(localized: "在线更新由 MetaCubeX 提供，离线时可用内置版本。", table: "Settings"))
                    Spacer(minLength: 0)
                    Button(String(localized: "检查更新", table: "Settings")) {
                        Task { await geo?.update() }
                    }
                        .buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(geo?.updating == true).disabled(geo == nil).fixedSize()
                }.padding(.top, theme.metrics.medium)
            }.task { await geo?.refresh() }
            if legacy || address {
                WaylineSettingsSection(String(localized: "旧版自定义地址", table: "Settings"), symbol: "link") {
                    database("GeoIP", .geoIP, $editor.draft.geo.geoIP).setting(.geoIP)
                    database("GeoSite", .geoSite, $editor.draft.geo.geoSite).setting(.geoSite)
                    database("MMDB", .mmdb, $editor.draft.geo.mmdb).setting(.mmdb)
                    database("ASN", .asn, $editor.draft.geo.asn).setting(.asn)
                    note(String(localized: "这些地址仅保留为旧版偏好。在线更新使用 MetaCubeX。", table: "Settings"))
                }
            }
        }
    }

    @ViewBuilder private var geoInterval: some View {
        let hours = editor.draft.geo.intervalHours
        let choices = [24, 72, 168, 336, 720]
        if !(1...720).contains(hours) || focusedStep == .geoInterval {
            step(.geoInterval, String(localized: "更新间隔"), $editor.draft.geo.intervalHours, 1...720, String(localized: "小时"))
        } else {
            WaylineSettingsRow(title: String(localized: "更新间隔"), width: .short) {
                let custom = choices.contains(hours) ? [] : [(hours, String(localized: "\(hours) 小时", table: "Settings"))]
                WaylinePicker(title: String(localized: "更新间隔"), selection: $editor.draft.geo.intervalHours,
                              choices: custom + choices.map { ($0, String(localized: "\($0 / 24) 天", table: "Settings")) }, style: .compact)
            }.disabled(!editor.draft.geo.autoUpdate)
        }
    }

    private func database(_ title: String, _ field: SettingID, _ value: Binding<String>) -> some View {
        WaylineSettingsRow(title: title, width: .flexible) {
            WaylineTextField(title: title + String(localized: " 下载地址", table: "Settings"), text: value, prompt: String(localized: "使用默认来源", table: "Settings"), size: .compact,
                             invalid: feedback.presentation.failure(for: .core)?.field == field)
        }
    }

    private var engineAction: String {
        if model.settings.checkingPorts { return String(localized: "取消检测") }
        if case .starting = model.power.phase { return String(localized: "取消启动") }
        return String(localized: "启动本地代理")
    }

    private var management: some View {
        Group {
            WaylineSettingsSection("本地代理", symbol: "cpu") {
                WaylineSettingsRow(title: String(localized: "运行状态")) { WaylineStatusBadge(model.runtimeStatus, style: .inline, marker: .dot).help(model.statusTitle) }
                WaylineSettingsRow(title: String(localized: "\(model.core.descriptor.name) 版本", table: "Settings")) { Text(model.local == nil ? String(localized: "模拟") : model.core.descriptor.version) }
                #if arch(arm64)
                WaylineSettingsRow(title: String(localized: "应用架构", table: "Settings")) { Text("arm64") }
                #else
                WaylineSettingsRow(title: String(localized: "应用架构", table: "Settings")) { Text("x86_64") }
                #endif
                Divider()
                HStack {
                    if model.running {
                        Button("停止本地代理") { model.settings.stopPower() }
                    } else {
                        Button(engineAction) {
                            if model.settings.checkingPorts { model.settings.cancelPortCheck() }
                            else if case .starting = model.power.phase { model.settings.stopPower() }
                            else { model.settings.startLocal() }
                        }
                    }
                    Button(String(localized: "重启本地代理", table: "Settings")) { model.settings.restartPower() }.disabled(!model.running)
                }.buttonStyle(.waylineSecondary).controlSize(.regular)
                    .padding(.vertical, theme.metrics.small)
                note(String(localized: "与概览和菜单栏共享运行状态。", table: "Settings"))
            }.setting(.engine)
            WaylineSettingsSection(String(localized: "参数检查", table: "Settings"), symbol: "checkmark.shield", spacing: theme.metrics.medium) {
                Button(String(localized: "检查当前草稿", table: "Settings")) { checkMessage = editor.issue; check = true }.setting(.check)
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                Button(String(localized: "查看已保存设置（脱敏）", table: "Settings")) { preview = true }.setting(.preview)
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                note(String(localized: "草稿检查仅验证本地参数。预览不包含尚未保存的更改。", table: "Settings"))
            }
        }
    }
}
