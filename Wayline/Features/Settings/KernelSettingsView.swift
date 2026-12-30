import SwiftUI
import WaylineDomain
import WaylineApplication

enum KernelSection: String, CaseIterable {
    case connection = "连接", sniffing = "流量识别", geography = "地理数据库", management = "管理"
}

struct KernelSettingsView: View {
    @Environment(\.settingLocation) private var location
    @Environment(\.wayline) private var theme
    @Environment(SettingsFeedback.self) private var feedback
    @Bindable var editor: KernelEditor
    let model: OverviewModel
    var testingPage = false
    @FocusState private var focusedStep: SettingID?
    @ViewState private var section = KernelSection.connection
    @ViewState private var preview = false
    @ViewState private var check = false
    @ViewState private var checkMessage: String?
    @ViewState private var measuring = false
    @ViewState private var result = ""

    var body: some View {
        if testingPage { testingSettings } else { coreSettings }
    }

    private var testingSettings: some View {
        VStack(spacing: 0) {
            HStack {
                Text("测速与检测").font(theme.fonts.contentTitle)
                Spacer()
                SettingsDefaultsButton(
                    field: .testingDefaults, isDefault: editor.draft.speedTest == KernelSettings().speedTest,
                    detail: String(localized: "将恢复并发数量、节点测速、自动测速和延迟颜色阈值。", table: "Settings"),
                    overwrite: feedback.presentation.changed.contains(.testing) ?
                        String(localized: "本页尚未保存的修改将被覆盖。", table: "Settings") : nil
                ) {
                    focusedStep = nil
                    editor.draft.speedTest = KernelSettings().speedTest
                }
            }.padding(.horizontal, theme.metrics.large).padding(.top, theme.metrics.large)
            WaylineScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                    testing
                }.padding(theme.metrics.large)
            }
            if feedback.presentation.changed.contains(.testing) || feedback.presentation.changed.count > 1 {
                DraftActions(page: .testing, discard: {
                    focusedStep = nil
                    editor.draft.speedTest = editor.store.settings.kernel.speedTest
                }) {
                    focusedStep = nil
                    feedback.saveCurrent(.testing)
                }
            }
        }
        .font(theme.fonts.body)
        .onChange(of: editor.draft.speedTest.automatic) { _, enabled in
            if !enabled && focusedStep == .testInterval { focusedStep = nil }
        }
        .onChange(of: editor.draft.speedTest) { result = "" }
        .onChange(of: editor.store.settings.kernel.speedTest) { focusedStep = nil }
    }

    private var coreSettings: some View {
        VStack(spacing: 0) {
            VStack(spacing: theme.metrics.medium) {
                HStack {
                    Text("内核设置").font(theme.fonts.contentTitle)
                    Spacer()
                    SettingsDefaultsButton(
                        field: .kernelDefaults, isDefault: editor.coreIsDefault,
                        detail: String(localized: "将恢复全部内核分类的参数，包括自定义地址和列表。保存后应用到本地代理。", table: "Settings"),
                        overwrite: editor.coreChanged ? String(localized: "所有内核分类中尚未保存的修改将被覆盖。", table: "Settings") : nil
                    ) {
                        focusedStep = nil
                        editor.loadCore(KernelSettings())
                    }
                }
                WaylineSegments(title: String(localized: "内核分类", table: "Settings"), values: KernelSection.allCases, selection: $section) { $0.localizedTitle }
            }.padding(.horizontal, theme.metrics.large).padding(.top, theme.metrics.large)
            WaylineScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                    switch section {
                    case .connection: connection
                    case .sniffing: identification
                    case .geography: geography
                    case .management: management
                    }
                }.padding(theme.metrics.large)
            }.id(section)
            if feedback.presentation.changed.contains(.core) || feedback.presentation.changed.count > 1 { actions }
        }
        .font(theme.fonts.body)
        .onChange(of: section) { focusedStep = nil }
        .onChange(of: editor.draft.keepAlive) { _, enabled in
            if !enabled && (focusedStep == .idle || focusedStep == .interval) { focusedStep = nil }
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
            editor.loadCore(editor.store.settings.kernel)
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
            WaylineSettingsSection(String(localized: "连接行为", table: "Settings"), icon: SettingsIcon.network) {
                toggle(String(localized: "启用 IPv6", table: "Settings"), $editor.draft.ipv6).setting(.connection)
                InlineCheck(.ipv6, page: .core, link: .ipv6)
                toggle(String(localized: "TCP 并发连接", table: "Settings"), $editor.draft.tcpConcurrent).setting(.tcp)
                toggle(String(localized: "统一延迟计算", table: "Settings"), $editor.draft.unifiedDelay).setting(.delay)
                Divider()
                picker(String(localized: "出口网卡"), $editor.draft.interfaceName, interfaces).setting(.interface)
                HStack {
                    note(String(localized: "TUN 仅支持自动选择出口网卡。更改网卡前请先停止 TUN。", table: "Settings"))
                    Spacer()
                    Button(String(localized: "刷新网卡", table: "Settings"), systemImage: "arrow.clockwise") { editor.refresh() }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }.padding(.vertical, theme.metrics.small)
                InlineCheck(.interface, page: .core)
                InlineCheck(.detection, page: .core, link: .routing)
                picker(String(localized: "默认客户端指纹", table: "Settings"), $editor.draft.fingerprint, KernelSettings.Fingerprint.allCases.map {
                    ($0, $0 == .automatic ? String(localized: "内核默认") : $0.rawValue)
                }).setting(.fingerprint)
                note(String(localized: "仅为支持指纹的 TLS 节点补充缺省值。节点指定的指纹和内核转换分享链接时生成的指纹优先。", table: "Settings"))
                    .padding(.top, theme.metrics.small)
            }
            WaylineSettingsSection(String(localized: "TCP 连接保活", table: "Settings"), icon: SettingsIcon.keepAlive) {
                toggle(String(localized: "启用连接保活", table: "Settings"), $editor.draft.keepAlive).setting(.keepAlive)
                timing(.idle, String(localized: "秒"))
                timing(.interval, String(localized: "秒"))
            }
        }
    }

    private var processConflict: String? {
        guard editor.draft.processMode == .off else { return nil }
        var issues = [String]()
        if let rule = model.rulePlan.personal.first(where: { !$0.applications.isEmpty }) {
            issues.append(String(localized: "分流规则「\(rule.name)」需要进程查找。", table: "Settings"))
        }
        if model.effective?.rules?.requiresProcess == true {
            issues.append(String(localized: "当前配置中的规则需要进程查找。", table: "Settings"))
        }
        return issues.isEmpty ? nil : issues.joined(separator: "\n")
    }

    private var identification: some View {
        Group {
            WaylineSettingsSection(String(localized: "进程识别", table: "Settings"), icon: SettingsIcon.process) {
                picker(String(localized: "进程查找模式", table: "Settings"), $editor.draft.processMode,
                       [(.strict, String(localized: "自动（按需）", table: "Settings")), (.always, String(localized: "始终", table: "Settings")), (.off, String(localized: "关闭", table: "Settings"))]).setting(.process)
                    .padding(.bottom, theme.metrics.small)
                if editor.draft.processMode == .off {
                    if let processConflict {
                        Text(processConflict).foregroundStyle(theme.colors.error).fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, theme.metrics.small)
                    }
                    Text("若生效规则或规则集依赖进程，关闭后新配置将无法启动或应用。运行中的代理可能继续使用上次配置。", tableName: "Settings")
                        .foregroundStyle(theme.colors.warning).fixedSize(horizontal: false, vertical: true)
                } else {
                    note(String(localized: "默认始终尝试识别新连接的进程。选择自动时，仅在分流规则需要时查找进程。", table: "Settings"))
                }
            }
            WaylineSettingsSection(String(localized: "域名嗅探", table: "Settings"), icon: SettingsIcon.sniffing) {
                picker(String(localized: "嗅探模式", table: "Settings"), $editor.draft.sniffer.mode, [
                    (.automatic, String(localized: "自动", table: "Settings")),
                    (.off, String(localized: "关闭", table: "Settings")),
                    (.custom, String(localized: "自定义", table: "Settings"))
                ]).setting(.sniffer)
                switch editor.draft.sniffer.mode {
                case .automatic:
                    note(String(localized: "自动识别常用网页端口的域名，用于分流。跳过本机回环连接，不改写目标地址。", table: "Settings"))
                case .off:
                    note(String(localized: "不从流量中识别域名。域名规则仍可使用代理请求或 DNS 提供的域名。", table: "Settings"))
                case .custom:
                    HStack(spacing: 20) {
                        Toggle("HTTP", isOn: $editor.draft.sniffer.http).waylineCheckbox()
                        Toggle("TLS", isOn: $editor.draft.sniffer.tls).waylineCheckbox()
                        Toggle("QUIC", isOn: $editor.draft.sniffer.quic).waylineCheckbox()
                    }.padding(.top, theme.metrics.small).setting(.protocols)
                    toggle(String(localized: "使用嗅探结果覆盖目标地址", table: "Settings"), $editor.draft.sniffer.overrideDestination).setting(.override)
                    Divider()
                    note(String(localized: "每行一个域名，支持 *.example.org 和 +.example.org。切换模式会保留自定义设置。", table: "Settings")).padding(.top, theme.metrics.small)
                    domainList(String(localized: "强制嗅探"), $editor.force).setting(.force)
                    domainList(String(localized: "跳过嗅探"), $editor.skip).setting(.skip)
                }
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
            WaylineSettingsSection(String(localized: "通用设置", table: "Settings"), icon: SettingsIcon.advanced) {
                step(.concurrency, String(localized: "并发测速数量"), $editor.draft.speedTest.concurrency, KernelSettings.SpeedTest.concurrencyRange, String(localized: "个", table: "Settings")).setting(.concurrency)
                note(String(localized: "节点测速、服务选线、服务可用性检测、DNS 服务器测速和查询出口测速各自使用此并发上限。保存后从下次检测生效。", table: "Settings"))
            }
            WaylineSettingsSection(String(localized: "节点测速", table: "Settings"), icon: SettingsIcon.latency) {
                WaylineFormField(title: String(localized: "测速地址"), help: String(localized: "留空使用默认地址。自定义 HTTP(S) 地址不能包含凭据或片段。", table: "Settings")) {
                    WaylineTextField(title: String(localized: "测速地址"), text: $editor.draft.speedTest.url,
                                     prompt: KernelSettings.SpeedTest.defaultURL,
                                     issue: feedback.presentation.failure(for: .testing).flatMap { $0.field == .url ? $0.message : nil })
                }.padding(.top, theme.metrics.medium).setting(.url)
                step(.timeout, String(localized: "超时时间"), $editor.draft.speedTest.timeout, 1...60, String(localized: "秒")).setting(.timeout)
                picker(String(localized: "测速范围", table: "Settings"), $editor.draft.speedTest.scope,
                       [(.profile, String(localized: "当前配置已选节点", table: "Settings")), (.all, String(localized: "全部节点")), (.favorites, String(localized: "收藏节点"))]).setting(.scope)
                HStack {
                    Button("测速") { Task { await measure() } }
                        .buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(measuring)
                    .disabled(feedback.presentation.rows(for: .testing).contains { $0.targets.contains(.testing) && $0.level == .error })
                    note(result.isEmpty ? String(localized: "可直接试测当前地址和超时，无需保存。个人代理和代理链优先使用各自的测速设置。", table: "Settings") : result)
                }.setting(.measure).padding(.top, theme.metrics.small)
            }
            WaylineSettingsSection(String(localized: "自动测速", table: "Settings"), icon: SettingsIcon.schedule) {
                toggle(String(localized: "定时测速", table: "Settings"), $editor.draft.speedTest.automatic).setting(.automatic)
                timing(.testInterval, String(localized: "分钟"))
                toggle(String(localized: "启动后测速", table: "Settings"), $editor.draft.speedTest.onLaunch).setting(.launch)
                toggle(String(localized: "网络变化后重新测速", table: "Settings"), $editor.draft.speedTest.onNetworkChange).setting(.network)
                note(String(localized: "本地代理运行时按所选范围自动测速。策略组健康检查独立运行。", table: "Settings"))
            }
            WaylineSettingsSection(String(localized: "延迟颜色阈值", table: "Settings"), icon: SettingsIcon.appearance) {
                step(.fast, String(localized: "低延迟上限"), $editor.draft.speedTest.fastMilliseconds, 1...9999, "ms").setting(.fast)
                step(.slow, String(localized: "高延迟下限"), $editor.draft.speedTest.slowMilliseconds, 2...10000, "ms").setting(.slow)
                note(String(localized: "保存后应用于菜单栏、代理和我的代理。低延迟为绿色，中间区间为橙色，高延迟、超时和失败为红色。", table: "Settings"))
            }
        }
    }

    private func measure() async {
        measuring = true
        defer { measuring = false }
        var settings = KernelSettings()
        settings.speedTest = editor.draft.speedTest
        let test: KernelSettings.SpeedTest
        do { test = try settings.validated(force: "", skip: "").speedTest }
        catch { result = error.localizedDescription; return }
        let targets = model.measurementTargets(test)
        guard !targets.isEmpty else { result = String(localized: "所选范围内没有节点。", table: "Settings"); return }
        do {
            let count = try await model.nodes.measure(targets, concurrency: test.concurrency, test: test)
            let summary = model.nodes.summary(for: targets, speed: test)
            let missed = targets.count - summary.count
            result = String(localized: "已测 \(summary.count) 个节点，\(count) 个可用，\(summary.timeouts + summary.failures) 个超时或失败，\(missed) 个未执行。", table: "Settings")
        } catch { result = String(localized: "测速未完成，请检查运行状态和节点是否已加载。") }
    }

    private var geography: some View {
        let geo = model.geography
        let saved = editor.store.settings.kernel.geo
        let legacy = [saved.geoIP, saved.geoSite, saved.mmdb, saved.asn].contains { !$0.isEmpty }
        let address = location.map { [.geoIP, .geoSite, .mmdb, .asn].contains($0.field) } ?? false
        return Group {
            WaylineSettingsSection(String(localized: "GeoIP 国家数据库", table: "Settings"), icon: SettingsIcon.geoIP, actions: {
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
            serviceSettings
            if legacy || address {
                WaylineSettingsSection(String(localized: "旧版自定义地址", table: "Settings"), icon: SettingsIcon.address) {
                    database("GeoIP", .geoIP, $editor.draft.geo.geoIP).setting(.geoIP)
                    database("GeoSite", .geoSite, $editor.draft.geo.geoSite).setting(.geoSite)
                    database("MMDB", .mmdb, $editor.draft.geo.mmdb).setting(.mmdb)
                    database("ASN", .asn, $editor.draft.geo.asn).setting(.asn)
                    note(String(localized: "这些地址仅保留为旧版偏好。在线更新使用 MetaCubeX。", table: "Settings"))
                }
            }
        }
    }

    private var serviceSettings: some View {
        let service = model.serviceLibrary
        let current = model.personal.value.services
        return WaylineSettingsSection(String(localized: "服务库", table: "Rules"), icon: SettingsIcon.geoIP) {
            WaylineSettingsRow(title: String(localized: "数据版本", table: "Settings")) {
                Text(current.official?.uuidString ?? "—").textSelection(.enabled).font(theme.fonts.compactBody)
            }
            if !current.restored.isEmpty { note(String(localized: "部分服务来自备份", table: "Rules")) }
            WaylineSettingsRow(title: String(localized: "上次检查", table: "Settings")) {
                Text(service?.checked?.formatted(date: .abbreviated, time: .shortened) ?? "—")
            }
            toggle(String(localized: "自动更新"), Binding(get: { editor.draft.automaticServices ?? true },
                                                      set: { editor.draft.automaticServices = $0 ? nil : false }))
            WaylineSettingsRow(title: String(localized: "更新间隔")) {
                WaylinePicker(title: String(localized: "更新间隔"),
                              selection: Binding(get: { editor.draft.serviceIntervalDays ?? .weekly },
                                                 set: { editor.draft.serviceIntervalDays = $0 == .weekly ? nil : $0 }),
                              choices: KernelSettings.ServiceInterval.allCases.map {
                                  ($0, $0 == .daily ? String(localized: "1 天", table: "Settings")
                                       : String(localized: "\($0.rawValue) 天", table: "Settings"))
                              }, style: .compact)
            }.disabled(editor.draft.automaticServices == false)
            HStack {
                if let message = service?.message { note(message) }
                else if service?.pending == true { note(String(localized: "新版本将在下次启动代理时生效。", table: "Rules")) }
                Spacer()
                Button(String(localized: "检查更新", table: "Settings")) {
                    Task { await service?.check(manual: true) }
                }.buttonStyle(.waylineSecondary).waylineLoading(service?.checking == true).disabled(service == nil)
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
                             issue: feedback.presentation.failure(for: .core).flatMap { $0.field == field ? $0.message : nil })
        }
    }

    private var engineAction: String {
        if model.settings.checkingPorts { return String(localized: "取消检测") }
        if case .starting = model.power.phase { return String(localized: "取消启动") }
        return String(localized: "启动本地代理")
    }

    private var management: some View {
        Group {
            WaylineSettingsSection("本地代理", icon: SettingsIcon.core) {
                WaylineSettingsRow(title: String(localized: "运行状态")) { WaylineStatusBadge(model.runtimeStatus, style: .inline, marker: .dot).help(model.statusTitle) }
                if let message = model.local?.message {
                    Text(message).foregroundStyle(theme.colors.warning).fixedSize(horizontal: false, vertical: true)
                }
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
                if model.systemProxyEnabled && model.tunEnabled {
                    note(String(localized: "停止本地代理会同时关闭系统代理和 TUN。", table: "Settings"))
                } else if model.systemProxyEnabled {
                    note(String(localized: "停止本地代理会同时关闭系统代理。", table: "Settings"))
                } else if model.tunEnabled {
                    note(String(localized: "停止本地代理会同时关闭 TUN。", table: "Settings"))
                } else {
                    note(String(localized: "与概览和菜单栏共享运行状态。", table: "Settings"))
                }
            }.setting(.engine)
            WaylineSettingsSection(String(localized: "参数检查", table: "Settings"), icon: SettingsIcon.validation, spacing: theme.metrics.medium) {
                Button(String(localized: "检查当前草稿", table: "Settings")) {
                    var core = editor.draft
                    core.speedTest = KernelSettings().speedTest
                    do {
                        _ = try core.validated(force: editor.force, skip: editor.skip)
                        checkMessage = processConflict
                    } catch { checkMessage = error.localizedDescription }
                    check = true
                }.setting(.check)
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                Button(String(localized: "查看已保存设置（脱敏）", table: "Settings")) { preview = true }.setting(.preview)
                    .buttonStyle(.waylineSecondary).controlSize(.regular)
                note(String(localized: "草稿检查仅验证本地参数。预览不包含尚未保存的更改。", table: "Settings"))
            }
        }
    }
}
