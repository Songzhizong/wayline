import WaylineSystemProxy
import WaylineDomain
import SwiftUI
import WaylineApplication
import WaylineRuntimeAPI

struct AboutCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let navigation: SettingsNavigation
    let panel: MacPanel

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(String(localized: "关于 Wayline", table: "Settings")) {
                navigation.show(.version)
                panel.present { openWindow(id: "main") }
            }
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") {
                panel.present(settings: true) { openWindow(id: "main") }
            }.keyboardShortcut(",", modifiers: .command)
        }
    }
}

private struct BuildInfo {
    let core: CoreDescriptor
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? String(localized: "未知")
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? String(localized: "未知")
    let system = ProcessInfo.processInfo.operatingSystemVersion
    var macOS: String { "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)" }
    #if arch(arm64)
    let architecture = "Apple silicon · arm64"
    #else
    var architecture: String {
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let status = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0)
        return status == 0 && translated == 1 ? "Apple silicon · x86_64（Rosetta）" : "x86_64"
    }
    #endif
    #if DEBUG
    let channel = String(localized: "开发版")
    #else
    let channel = String(localized: "正式版")
    #endif

    var summary: String {
        "Wayline \(version) (\(build)) · \(channel)\nmacOS \(macOS) · \(architecture)\n\(core.name) \(core.version) / \(HelperIdentity.name)"
    }
}

struct AboutSettingsView: View {
    @Environment(\.wayline) private var theme
    let session: AppSession
    private var info: BuildInfo { BuildInfo(core: session.overview.core.descriptor) }
    @ViewState private var checking = false
    @ViewState private var result: ReleaseCheck?
    @ViewState private var sheet: Detail?

    private enum Detail: String, Identifiable {
        case changes = "更新记录", licenses = "开源许可"
        var id: Self { self }
        var icon: String { self == .changes ? "clock.arrow.circlepath" : "doc.text" }
    }

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                HStack {
                    Text("关于").font(theme.fonts.pageTitle)
                    Spacer()
                    WaylineCopyButton(title: String(localized: "复制版本信息", table: "Settings")) { info.summary }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }
                identity
                environment.setting(.environment)
                WaylineCard {
                    VStack(spacing: 0) {
                        detailButton(.changes).setting(.changes)
                        Divider()
                        detailButton(.licenses).setting(.licenses)
                    }
                }
            }.padding(20)
        }
        .sheet(item: $sheet) { detail in
            dialog(detail)
        }
    }

    private var identity: some View {
        WaylineCard {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                HStack(spacing: theme.metrics.large) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().interpolation(.high).scaledToFit()
                        .frame(width: 88, height: 88).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: theme.metrics.small) {
                        Text("Wayline").font(theme.fonts.pageTitle)
                        Text("macOS 代理与应用分流客户端", tableName: "Settings").foregroundStyle(theme.colors.muted)
                        Text("版本 \(info.version)（构建 \(info.build)） · \(info.channel)", tableName: "Settings")
                            .font(theme.fonts.compactBody).textSelection(.enabled)
                    }.setting(.version)
                    Spacer(minLength: 0)
                }
                Divider()
                HStack(spacing: theme.metrics.medium) {
                    Button(String(localized: "检查更新", table: "Settings"), systemImage: "arrow.triangle.2.circlepath") {
                        checking = true
                        Task {
                            let outcome = await session.checkRelease(info.version)
                            result = outcome
                            switch outcome {
                            case .current: session.log(.releaseCurrent)
                            case .newer, .installable: session.log(.releaseAvailable)
                            case .rateLimited: session.log(.releaseFailed, reason: .rateLimited)
                            case .invalidVersion: session.log(.releaseFailed, reason: .invalid)
                            case .unavailable: session.log(.releaseFailed, reason: .unavailable)
                            case .failed: session.log(.releaseFailed, reason: .network)
                            }
                            checking = false
                        }
                    }.buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(checking).fixedSize()
                    if !checking { Text(status).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                            .fixedSize(horizontal: false, vertical: true) }
                    Spacer(minLength: 0)
                    Link(String(localized: "发布页 ↗", table: "Settings"), destination: WaylineReleases.page).fixedSize()
                }.setting(.update)
                if case let .installable(tag, image) = result, let installation = session.installation, !installation.preview {
                    Button(String(localized: "下载并安装", table: "Settings")) {
                        Task { await installation.maintain(session, uninstall: false, deleteData: false,
                                                           update: (tag, image)) }
                    }.buttonStyle(.waylineSecondary).disabled(checking || installation.busy)
                        .waylineLoading(installation.busy)
                    Text("更新会备份应用并重启。系统代理服务未变时沿用已有授权，并恢复更新前开启的系统代理；服务变更时需重新授权。", tableName: "Settings")
                        .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    if let message = installation.message { WaylineNotice(message, kind: .error) }
                }
            }
        }
    }

    private var status: String {
        switch result {
        case nil: String(localized: "手动查询 GitHub 正式版本", table: "Settings")
        case .current: String(localized: "当前版本已是最新或高于公开版本。", table: "Settings")
        case .newer(let version), .installable(let version, _): String(localized: "发现新版本 \(version)", table: "Settings")
        case .unavailable: String(localized: "没有可访问的公开正式版本。", table: "Settings")
        case .invalidVersion: String(localized: "无法比较版本，请查看发布页。", table: "Settings")
        case .rateLimited: String(localized: "GitHub 请求过于频繁，请稍后重试。", table: "Settings")
        case .failed: String(localized: "检查失败，请稍后重试。", table: "Settings")
        }
    }

    private var environment: some View {
        WaylineSettingsSection(String(localized: "运行环境", table: "Settings"), symbol: "desktopcomputer") {
            row(String(localized: "macOS 版本", table: "Settings"), info.macOS)
            row(String(localized: "CPU 与运行架构", table: "Settings"), info.architecture)
            Divider()
            row(String(localized: "\(info.core.name) 内核", table: "Settings"), String(localized: "\(info.core.version) · 本地代理", table: "Settings"))
            row(String(localized: "\(HelperIdentity.name) 系统服务", table: "Settings"), session.overview.local?.capture?.service ?? String(localized: "隔离环境", table: "Settings"))
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        WaylineSettingsRow(title: name) {
            Text(value).foregroundStyle(theme.colors.muted).textSelection(.enabled)
        }
    }

    private func detailButton(_ item: Detail) -> some View {
        Button { sheet = item } label: {
            WaylineSettingsRow(title: item.localizedTitle, symbol: item.icon) {
                Text(item == .changes ? info.version : "Mihomo · Yams · LibYAML · DB-IP")
                    .foregroundStyle(theme.colors.muted).font(theme.fonts.settingStatus)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(item.localizedTitle)
    }

    private func dialog(_ item: Detail) -> some View {
        FrostDialog(size: .standard, title: item.localizedTitle,
                    subtitle: item == .changes ? String(localized: "当前构建 · \(info.version)（\(info.build)）", table: "Settings") : String(localized: "Wayline 使用的开源组件", table: "Settings"),
                    symbol: item.icon, primary: String(localized: "完成"), submit: { sheet = nil }) {
            switch item {
            case .changes:
                DialogSection(title: String(localized: "当前版本", table: "Settings")) {
                    Text("概览和菜单栏共享运行状态，可切换配置和默认代理模式。", tableName: "Settings")
                    Text("配置来源支持远程订阅、本地 YAML 副本、资源覆写与更新历史。", tableName: "Settings")
                    Text("全局设置支持启动、外观、本地代理、系统代理、TUN 与内核偏好，并提供本地诊断和加密备份。", tableName: "Settings")
                }
                WaylineNotice(String(localized: "系统代理仅影响遵循系统设置的应用。TUN 尚未开放。", table: "Settings"), kind: .info)
                Link(String(localized: "在 GitHub 查看发布记录 ↗", table: "Settings"), destination: WaylineReleases.page)
            case .licenses:
                DialogSection(title: "WaylineCore · GPLv3") {
                    Link("Mihomo v1.19.35 ↗", destination: URL(string: "https://github.com/MetaCubeX/mihomo/tree/v1.19.35")!)
                    Text("WaylineCore 包含 Mihomo，按 GNU 通用公共许可证第 3 版分发，不提供担保。", tableName: "Settings")
                        .font(theme.fonts.compactBody)
                    if let source = Bundle.main.url(forResource: "WaylineCore-source", withExtension: "tar.gz") {
                        Button(String(localized: "在访达中显示源码和许可", table: "Settings")) {
                            NSWorkspace.shared.activateFileViewerSelecting([source])
                        }.buttonStyle(.waylineSecondary).controlSize(.regular)
                    } else {
                        Link(String(localized: "GNU GPL 第 3 版 ↗", table: "Settings"), destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
                    }
                }
                DialogSection(title: String(localized: "内置 GeoIP 数据库", table: "Settings")) {
                    Link("IP to Country Lite · DB-IP.com ↗", destination: URL(string: "https://db-ip.com/db/download/ip-to-country-lite")!)
                    Link("CC BY 4.0 ↗", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                    Text("仅解压并重命名，数据内容未修改。", tableName: "Settings").font(theme.fonts.compactBody)
                }
                DialogSection {
                    Link("Yams 6.2.1 ↗", destination: URL(string: "https://github.com/jpsim/Yams")!)
                    Link("LibYAML ↗", destination: URL(string: "https://github.com/yaml/libyaml")!)
                }
                Text(OpenSourceNotices.mit).font(theme.fonts.compactBody).textSelection(.enabled)
            }
        }
    }
}
