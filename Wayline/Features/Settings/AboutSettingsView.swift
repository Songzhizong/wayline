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
    var channel: String {
        guard let stamp = Bundle.main.object(forInfoDictionaryKey: "WaylineLocalBuild") as? String else {
            return String(localized: "正式版")
        }
        return String(localized: "本地构建", table: "Settings") + " " + stamp
    }
    #endif

    var summary: String {
        "Wayline \(version) · \(channel)\nmacOS \(macOS) · \(architecture)\n\(core.name) \(core.version) / \(HelperIdentity.name)"
    }
}

struct AboutSettingsView: View {
    private static let appIcon = ApplicationIconArtwork(NSApp.applicationIconImage)
    @Environment(\.wayline) private var theme
    let session: AppSession
    private var info: BuildInfo { BuildInfo(core: session.overview.core.descriptor) }
    private var updates: SoftwareUpdate { session.softwareUpdate }
    @ViewState private var showingLicenses = false

    var body: some View {
        WaylineScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.cardGap) {
                HStack {
                    Text("关于").font(theme.fonts.contentTitle)
                    Spacer()
                    WaylineCopyButton(title: String(localized: "复制版本信息", table: "Settings")) { info.summary }
                        .buttonStyle(.waylineSecondary).controlSize(.regular)
                }
                identity
                environment.setting(.environment)
                WaylineCard {
                    VStack(spacing: 0) {
                        Link(destination: WaylineReleases.page) {
                            WaylineSettingsRow(title: SettingItem[.changes].title, symbol: "clock.arrow.circlepath") {
                                Text(verbatim: "GitHub ↗").font(theme.fonts.settingStatus).foregroundStyle(theme.colors.accent)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).setting(.changes)
                        Divider()
                        Button { showingLicenses = true } label: {
                            WaylineSettingsRow(title: SettingItem[.licenses].title, symbol: "doc.text") {
                                Text(verbatim: "Mihomo · Yams · LibYAML · DB-IP")
                                    .foregroundStyle(theme.colors.muted).font(theme.fonts.settingStatus)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(SettingItem[.licenses].title).setting(.licenses)
                    }
                }
            }.padding(theme.metrics.large)
        }
        .sheet(isPresented: $showingLicenses) { licensesDialog }
    }

    private var identity: some View {
        WaylineCard {
            VStack(alignment: .leading, spacing: theme.metrics.medium) {
                HStack(spacing: theme.metrics.large) {
                    Self.appIcon.view(size: 88).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: theme.metrics.small) {
                        Text("Wayline").font(theme.fonts.itemTitle)
                        Text("macOS 代理与应用分流客户端", tableName: "Settings").foregroundStyle(theme.colors.muted)
                        Text("版本 \(info.version) · \(info.channel)", tableName: "Settings")
                            .font(theme.fonts.compactBody).textSelection(.enabled)
                    }.setting(.version)
                    Spacer(minLength: 0)
                }
                Divider()
                HStack(spacing: theme.metrics.medium) {
                    Button(String(localized: "检查更新", table: "Settings"), systemImage: "arrow.triangle.2.circlepath") {
                        updates.checkNow()
                    }.buttonStyle(.waylineSecondary).controlSize(.regular).waylineLoading(updates.checking)
                        .disabled(!updates.canCheck).fixedSize()
                    if !updates.checking {
                        if canOffer {
                            Button(status) { updates.activate() }.buttonStyle(.waylineGhost).controlSize(.regular)
                        } else {
                            Text(status).foregroundStyle(theme.colors.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }.setting(.update)
                Divider()
                WaylineSettingsRow(title: String(localized: "自动检查更新", table: "Settings")) {
                    Toggle(String(localized: "自动检查更新", table: "Settings"), isOn: Binding(get: { updates.automatic }, set: { updates.setAutomatic($0) }))
                        .labelsHidden().toggleStyle(.switch).disabled(!updates.canDownload)
                }
                Text(updates.canDownload ? String(localized: "每天检查一次新版本。点击更新后下载，重启时间由你决定。", table: "Settings") :
                    String(localized: "安装到“应用程序”的正式版支持自动检查更新。", table: "Settings"))
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)

            }
        }
    }

    private var canOffer: Bool {
        guard updates.canCheck else { return false }
        if updates.phase == .failed { return true }
        switch updates.result {
        case .newer, .installable: return true
        default: return false
        }
    }

    private var status: String {
        if (canOffer || !updates.canCheck), let status = updates.status { return status }
        return switch updates.result {
        case nil: String(localized: "手动查询 GitHub 正式版本", table: "Settings")
        case .current: String(localized: "当前版本已是最新或高于公开版本。", table: "Settings")
        case .newer(let version), .installable(let version, _): String(localized: "发现新版本 \(version)", table: "Settings")
        case .unavailable: String(localized: "没有可访问的公开正式版本。", table: "Settings")
        case .invalidVersion: String(localized: "无法比较版本，请查看更新记录。", table: "Settings")
        case .rateLimited: String(localized: "GitHub 请求过于频繁，请稍后重试。", table: "Settings")
        case .failed: String(localized: "检查失败，请稍后重试。", table: "Settings")
        }
    }

    private var environment: some View {
        WaylineSettingsSection(String(localized: "运行环境", table: "Settings"), icon: SettingsIcon.environment) {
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

    private var licensesDialog: some View {
        FrostDialog(size: .standard, title: SettingItem[.licenses].title,
                    subtitle: String(localized: "Wayline 使用的开源组件", table: "Settings"),
                    symbol: "doc.text", primary: String(localized: "完成"), submit: { showingLicenses = false }) {
            DialogSection(title: "WaylineCore · GPLv3") {
                Link("Mihomo v1.19.36 ↗", destination: URL(string: "https://github.com/MetaCubeX/mihomo/tree/v1.19.36")!)
                Text("WaylineCore 包含 Mihomo，按 GNU 通用公共许可证第 3 版分发，不提供担保。", tableName: "Settings")
                    .font(theme.fonts.compactBody)
                Link(String(localized: "GNU GPL 第 3 版 ↗", table: "Settings"), destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
                if Bundle.main.url(forResource: "WaylineCore-source", withExtension: "sha256") != nil {
                    Link(String(localized: "下载此版本的内核源码 ↗", table: "Settings"),
                         destination: WaylineReleases.page.appending(path: "download/v\(info.version)/Wayline-\(info.version)-WaylineCore-source.tar.gz"))
                } else {
                    Link(String(localized: "浏览项目源码 ↗", table: "Settings"),
                         destination: WaylineReleases.page.deletingLastPathComponent())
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
