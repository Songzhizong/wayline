import WaylineSystemProxy
import WaylineDomain
import Foundation
import WaylineApplication
import WaylineMock
import WaylineRuntime
import WaylineRuntimeAPI
import WaylineBridgeMihomo
import WaylinePersistence

struct AppEnvironment: Sendable {
    var history = TrafficHistory(root: nil)
    var dnsFiles: DNSFiles?
    var dnsHelper: HelperClient?
    var installation: AppInstallation?
    var capture: SystemCapture?
    var runtime: (any RuntimeService)?
    var tunBridge: MihomoBridge?
    var inspectExit: ExitFetch = sampleExit
    var exitPath: @Sendable () -> Int? = { nil }
    var protectedCore: ProtectedCore?
    var makeDNSMeasurement: @Sendable (RuntimeConfiguration) async throws -> DNSMeasurement {
        { [protectedCore] in try await Self.bundledBridge(root: nil, protectedCore: protectedCore).dnsMeasurement($0) }
    }
    var makeMeasurement: @Sendable (RuntimeConfiguration, [String: String]) async throws -> NodeMeasurement {
        { [protectedCore] in try await Self.bundledBridge(root: nil, protectedCore: protectedCore).measurement($0, aliases: $1) }
    }
    // Simulated dashboards still preview the bundled rule syntax without starting the core.
    var core: any CoreDefinition.Type { runtime?.core ?? MihomoBridge.self }
    var previewDashboard: @Sendable () -> DashboardData = { MockEngine.dashboard }
    var dashboard: DashboardData {
        runtime == nil ? previewDashboard() :
            DashboardData(routes: [], profiles: [:], address: "127.0.0.1", connections: 0, traffic: { _ in (0,0) })
    }
    var makeConnections: @MainActor @Sendable () -> any ConnectionFeed = { MockConnections() }
    @MainActor func connectionStore(opened: @escaping (Connection) -> Void) -> ConnectionStore {
        if runtime != nil { return ConnectionStore() }
        let feed = makeConnections()
        (feed as? MockConnections)?.opened = opened
        return ConnectionStore(feed: feed)
    }
    let service: NodeService
    var ruleApplications = RuleApplications.system
    var sampleDelays: [String:Int] { runtime == nil ? MockEngine.sampleDelays : [:] }
    var lanAddresses: any LANAddressProviding = MockLANAddresses()
    var portChecker: any PortAvailabilityChecking = MockPortChecker()
    var lookupCountries: (@Sendable ([String]) async throws -> [String])?
    var countryDatabase: CountryDatabase?
    var personalFiles: PersonalFiles?
    var previewLibrary: @Sendable () throws -> PersonalLibrary = { PersonalLibrary() }
    var maintenance: MaintenanceFiles?
    var settingsRepository: (any SettingsRepository)?
    var subscriptions = MockEngine.subscriptions()
    var repository: (any SubscriptionRepository)?

    var makeSoftwareUpdate: @MainActor @Sendable (Bool) -> SoftwareUpdate = { _ in SoftwareUpdate() }
    var interfaceNames: @Sendable () throws -> [String] = { ["en0", "en1"] }
    var networkServices: @Sendable () throws -> [ProxyNetworkService] = {
        [.init(id: "wifi", name: "Wi-Fi"), .init(id: "ethernet", name: "以太网")]
    }
    var showDockIcon: @MainActor @Sendable (Bool) -> Bool = { _ in true }
    var makeLanguage: @MainActor @Sendable () -> LanguagePreferences = { LanguagePreferences() }
    var makeLoginItem: @MainActor @Sendable () -> any LoginItemService = { PreviewLoginItem() }
    var makePowerSession: @MainActor @Sendable () -> PowerSession = {
        PowerSession() {
            try await Task.sleep(for: .milliseconds(220))
        }
    }

    @MainActor static var live: Self {
        let paths = AppPaths.current
        let protectedCore: ProtectedCore = {
            try ServiceFiles.requireInstalledCore()
            return URL(fileURLWithPath: HelperIdentity.coreExecutable)
        }
        let verifier = bundledBridge(root: nil, protectedCore: protectedCore)
        let country = CountryDatabase(root: paths.root, resources: Bundle.main.resourceURL,
                                      validate: verifier.validateCountry)
        let helper = HelperClient(perform: ServiceInstaller.perform)
        let capture = SystemCapture(client: helper)
        var bridge = bundledBridge(root: paths.root, managedLaunch: helper.launchCore,
                                   protectedCore: protectedCore, loadCountry: { country.snapshot() })
        bridge.beforeListenerStop = {
            guard await capture.suspendForCoreStop() else { throw HelperFailure.recovery }
        }
        let runtime = RuntimeSession(bridge: bridge)
        var environment = Self(history: TrafficHistory(root: paths.root), dnsFiles: DNSFiles(root: paths.root), dnsHelper: helper, installation: AppInstallation.live(paths.root, helper: helper), capture: capture, runtime: runtime, inspectExit: exitFetch(runtime),
                    exitPath: MacLANAddresses.exitPath, service: NodeService(nodes: [],
                                         repository: JSONFavorites(directory: paths.data),
                                         engine: runtime),
                    lanAddresses: MacLANAddresses(),
                    portChecker: MacPortAvailabilityChecker(),
                    lookupCountries: { addresses in
                        guard let data = country.snapshot() else { return [] }
                        return try await verifier.countries(addresses, data: data)
                    },
                    countryDatabase: country,
                    personalFiles: PersonalFiles(directory: paths.data),
                    maintenance: MaintenanceFiles(root: paths.root),
                    settingsRepository: SettingsFiles(directory: paths.root,
                        legacyRates: UserDefaults.standard.object(forKey: "Wayline.menuBar.showsRates") as? Bool),
                    subscriptions: [],
                    repository: SubscriptionFiles(data: paths.data, subscriptions: paths.subscriptions),
                    makeSoftwareUpdate: { installed in
                        SoftwareUpdate(check: WaylineReleases.check,
                                       cache: installed ? URL.cachesDirectory.appending(path: "Wayline/SoftwareUpdate") : nil,
                                       defaults: installed ? .standard : nil)
                    },
                    interfaceNames: KernelInterfaces.names,
                    networkServices: ProxyNetworkServices.current,
                    showDockIcon: MacPanel.setDockVisible,
                    makeLanguage: { LanguagePreferences(defaults: .standard) },
                    makeLoginItem: { MacLoginItem() })
        environment.protectedCore = protectedCore
        environment.tunBridge = bridge
        return environment
    }

    @MainActor func makeSubscriptions() -> SubscriptionStore {
        if let repository { return SubscriptionStore(repository: repository) }
        return SubscriptionStore(items: subscriptions, fetch: MockEngine.fetchSubscription)
    }

    static func subscriptionPreview(_ count: Int) -> Self {
        var environment = Self.preview
        environment.subscriptions = Array(environment.subscriptions.prefix(count))
        #if DEBUG
        if CommandLine.arguments.contains("-PreviewServers") {
            environment.previewLibrary = {
                var library = PersonalLibrary()
                for (name, host, port) in [("美国示例节点", "us.example.com", 1080), ("东京示例节点", "jp.example.com", 443),
                                           ("示例代理", "192.0.2.12", 2080), ("备用代理", "edge.example.com", 8080)] {
                    library.servers.append(.init(yaml: "{name: \(name), type: socks5, server: \(host), port: \(port)}"))
                }
                return library
            }
        }
        if count > 0, CommandLine.arguments.contains("-OpenRules") {
            environment.previewLibrary = {
                let library = try MockConnections.previewLibrary()
                var web = PersonalRule()
                web.name = "示例规则"
                web.bundlePaths = ["/Applications/Safari.app", "/System/Applications/Utilities/Terminal.app"].map {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                }
                web.addresses = ["*.dev.example.org", "login.example.org"]
                web.exit = .personal(library.servers[2].id)
                var local = PersonalRule()
                local.name = "示例网段"
                local.addresses = ["192.0.2.0/24"]
                local.exit = .direct
                var exception = PersonalRule()
                exception.name = "测试服务器"
                exception.addresses = ["192.0.2.15"]
                exception.ports = "443"
                exception.transport = .tcp
                exception.exit = .personal(library.chains[0].id)
                if CommandLine.arguments.contains("-PreviewRuleFailure") {
                    local.exit = .node(source: UUID(), name: "示例节点 01")
                }
                if CommandLine.arguments.contains("-PreviewRuleGroups") {
                    var group = PersonalRule()
                    group.name = "示例规则组"
                    group.exit = local.exit
                    group.enabled = !CommandLine.arguments.contains("-PreviewRuleFailure")
                    local.exit = .direct
                    group.members = [web, exception]
                    return try library.replacingRules([local, group] + library.rules)
                }
                return try library.replacingRules([web, local, exception] + library.rules)
            }
        }
        if CommandLine.arguments.contains("-PreviewServiceLibrary") {
            environment.previewLibrary = {
                let catalog = try PersonalFiles.bundledServices()
                let groups = try PersonalFiles.presets().map { preset in
                    var group = PersonalRule()
                    group.name = preset.title
                    group.enabled = false
                    group.exit = .unassigned
                    group.members = []
                    try group.appendServices(preset.services.map(\.id), from: catalog)
                    return group
                }
                return try MockEngine.initialRules(groups, services: catalog)
            }
        }
        if CommandLine.arguments.contains("-OpenConnections") {
            if !CommandLine.arguments.contains("-PreviewServiceLibrary") {
                environment.previewLibrary = MockConnections.previewLibrary
            }
            let verification = CommandLine.arguments.contains("-PreviewRuleVerification")
            environment.makeConnections = { MockConnections(preview: true, verification: verification) }
        }
        if CommandLine.arguments.contains("-PreviewRuleEditor") {
            let apps = ["/Applications/Safari.app", "/System/Applications/Mail.app", "/System/Applications/Calendar.app",
                        "/System/Applications/Maps.app", "/System/Applications/Utilities/Terminal.app"].map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath()
            }
            environment.ruleApplications = RuleApplications(running: { apps }, byID: { id in
                apps.filter { Bundle(url: $0)?.bundleIdentifier == id }
            }, installed: { apps })
            environment.previewLibrary = {
                let services = try PersonalFiles.bundledServices()
                var library = try MockConnections.previewLibrary().binding(services)
                var policy = PersonalLibrary.Entry(yaml: "{name: 示例策略组 A, type: url-test, proxies: [双跳代理], include-all-proxies: true}")
                let broken = CommandLine.arguments.contains("-PreviewRuleFailure")
                if broken { policy.memberSources = [UUID()] }
                library.groups = [policy]
                var app = PersonalRule()
                app.name = "Safari"
                app.bundlePaths = [apps[0].path]
                app.exit = .direct
                var web = PersonalRule()
                web.name = "示例规则"
                web.addresses = ["login.example.org"]
                web.bundlePaths = app.bundlePaths
                web.exit = .personal(library.servers[0].id)
                var group = PersonalRule()
                group.name = "示例规则组"
                group.members = []
                group.exit = .personal(library.servers[1].id)
                try group.appendServices(["openai", "claude", "google-ai"], from: services)
                group.members[2].enabled = false
                var combined = PersonalRule()
                combined.name = "示例组合规则"
                combined.bundlePaths = apps.prefix(2).map(\.path)
                combined.serviceIDs = ["openai", "claude"]
                combined.addresses = ["+.example.net", "login.example.net", "*.example.org"] + (1...16).map { "api\($0).example.org" }
                combined.excludedAddresses = ["login.example.org"]
                combined.transport = .tcp
                combined.ports = "443"
                combined.exit = .personal(library.chains[0].id)
                var mixed = PersonalRule()
                mixed.name = "示例应用条件"
                mixed.bundlePaths = combined.bundlePaths
                mixed.processes = ["worker"]
                mixed.processPatterns = ["language_server_*", "/opt/example/*/tool"]
                mixed.exit = broken ? .personal(policy.id) : .unassigned
                var rules = [app, web, group, combined, mixed]
                if broken {
                    let chain = PersonalLibrary.Chain(name: "示例代理链", relay: .personal(library.servers[0].id),
                                                       exit: .node(UUID(), "示例节点 01"))
                    library.chains.append(chain)
                    var rule = PersonalRule()
                    rule.name = "示例规则 B"
                    rule.addresses = ["video.example.org"]
                    rule.exit = .personal(chain.id)
                    rules.append(rule)
                }
                if CommandLine.arguments.contains("-PreviewRuleVerification") {
                    for (name, address) in [("示例规则 A", "unknown.example.org"), ("示例规则 B", "ambiguous.example.org"),
                                            ("示例规则 C", "ambiguous.example.org")] {
                        var rule = PersonalRule()
                        rule.name = name
                        rule.addresses = [address]
                        rule.exit = .personal(library.servers[1].id)
                        rules.append(rule)
                    }
                }
                if CommandLine.arguments.contains("-PreviewManyRules") {
                    for index in 1...300 {
                        var row = PersonalRule()
                        row.name = "示例规则 \(index)"
                        row.addresses = ["host\(index).example.org"]
                        row.exit = .direct
                        rules.append(row)
                    }
                }
                return try library.replacingRules(rules)
            }
        }
        if CommandLine.arguments.contains("-PreviewSourceLibrary") {
            environment.repository = try? SubscriptionFiles.libraryPreview(environment.subscriptions)
        } else if CommandLine.arguments.contains("-PreviewProxyProviders") {
            environment.repository = try? SubscriptionFiles.providerPreview()
        }
        #endif
        return environment
    }

    #if DEBUG
    // Uses no subscriptions, credentials, saved settings or app lifecycle preferences.
    static var localTest: Self { isolatedRuntime(capture: nil) }

    static func isolatedRuntime(capture: SystemCapture?) -> Self {
        var bridge = bundledBridge(root: nil)
        bridge.beforeListenerStop = {
            if let capture, await !capture.suspendForCoreStop() { throw HelperFailure.recovery }
        }
        let engine = RuntimeSession(bridge: bridge)
        var environment = Self(capture: capture, runtime: engine, service: NodeService(nodes: [], repository: MemoryFavorites(), engine: engine),
                               portChecker: MacPortAvailabilityChecker(), subscriptions: [])
        if CommandLine.arguments.contains("-PreviewProxyProviders") {
            environment.tunBridge = bridge
            environment.repository = try? SubscriptionFiles.providerPreview()
        }
        return environment
    }
    #endif

    static var preview: Self {
        .init(service: NodeService(nodes: MockEngine.nodes, repository: MemoryFavorites(), engine: MockEngine()))
    }
}

extension AppEnvironment {
    static func bundledRuntime(root: URL?) -> any RuntimeService {
        RuntimeSession(bridge: bundledBridge(root: root))
    }

    private static func bundledBridge(root: URL?, tunGrant: (grant: TUNGrant, dns: DNSProcess, settings: DNSSettings, network: DNSNetwork)? = nil,
                                      managedLaunch: ManagedCoreLaunch? = nil,
                                      protectedCore: ProtectedCore? = nil,
                                      loadCountry: @escaping @Sendable () -> Data? = { nil }) -> MihomoBridge {
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        let digest = (try? Data(contentsOf: contents.appending(path: "Resources/Core.sha256"))) ?? Data()
        return MihomoBridge(executable: contents.appending(path: "Helpers/WaylineCore"),
                             expectedSHA256: digest, lockDirectory: root, tunGrant: tunGrant,
                             managedLaunch: managedLaunch, protectedCore: protectedCore, loadCountry: loadCountry)
    }
}

#if DEBUG
extension AppEnvironment {
    // Only a signed, disposable bundle with a sibling profile snapshot may
    // exercise the saved-selection path. No installed XPC service or updates.
    @MainActor static func verifyProfileTUN() async -> Never {
        let paths = AppPaths.current
        let snapshot = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "snapshot")
        guard getuid() != 0, getuid() == geteuid(),
              paths.root.standardizedFileURL.path == snapshot.standardizedFileURL.path,
              let line = readLine() else { exit(64) }
        let fields = line.split(separator: " ")
        guard fields.count == 2, let id = UUID(uuidString: String(fields[1])) else { exit(64) }
        let scope: TUNGrant.Scope
        switch fields[0] {
        case "check": scope = .checkDefault
        case "dual": scope = .dualTarget
        case "scoped": scope = .scopedIPv4
        case "ipv4": scope = .defaultIPv4
        default: exit(64)
        }
        let grant = TUNGrant(id: id, scope: scope)
        let files = SettingsFiles(directory: paths.root)
        let dns = DNSFiles(root: paths.root)
        guard let state = try? files.loadState(), let saved = try? files.loadSettings(),
              !saved.proxy.allowLan, saved.proxy.hasListener, let config = try? dns.read(),
              config.scope != "off", let network = try? MacDNS.current(), !network.conflict else { exit(65) }
        let country = CountryDatabase(root: paths.root, resources: Bundle.main.resourceURL,
                                      validate: bundledBridge(root: nil).validateCountry)
        let worker = DNSProcess()
        let bridge = bundledBridge(root: nil, tunGrant: (grant, worker, config, network),
                                   loadCountry: { country.snapshot() })
        let runtime = RuntimeSession(bridge: bridge)
        var environment = Self(runtime: runtime, service: NodeService(nodes: [], repository: MemoryFavorites(), engine: runtime),
                               portChecker: MacPortAvailabilityChecker(), countryDatabase: country,
                               personalFiles: PersonalFiles(directory: paths.data), settingsRepository: files,
                               subscriptions: [], repository: SubscriptionFiles(data: paths.data, subscriptions: paths.subscriptions))
        environment.dnsFiles = dns
        let session = AppSession(environment: environment)
        session.pauseUpdates()
        let model = session.overview
        func unchanged() -> Bool {
            let current = model.settings.state
            return model.profile == state.mockProfile && current.mockMode == state.mockMode &&
                   current.mockSelections == state.mockSelections && current.globalExits == state.globalExits
        }
        let deadline = ContinuousClock.now + .seconds(12)
        while model.effective == nil || !model.isCurrent(model.generation, store: session.subscriptions) {
            guard ContinuousClock.now < deadline else { exit(66) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard unchanged(), model.power.phase == .stopped else { exit(67) }
        model.settings.startLocal()
        let startup = ContinuousClock.now + .seconds(20)
        while model.power.phase != .localOnly && model.power.phase != .failed && ContinuousClock.now < startup {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard model.power.phase == .localOnly, scope != .checkDefault, unchanged(),
              model.local?.status?.profile == state.mockProfile, await runtime.status?.session == id else {
            await runtime.stop()
            exit(1)
        }
        do {
            try FileHandle.standardOutput.write(contentsOf: Data("profile-ready\n".utf8))
            let command = await Task.detached { readLine() }.value
            if command == "revoked" {
                let deadline = ContinuousClock.now + .seconds(3)
                while await runtime.status != nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard await runtime.status == nil else { throw RuntimeFailure.mismatch }
            } else {
                guard command == "stop", try await runtime.sample().status.session == id else {
                    throw RuntimeFailure.mismatch
                }
            }
            await runtime.stop()
            exit(unchanged() ? 0 : 67)
        } catch {
            await runtime.stop()
            exit(1)
        }
    }

    // Headless acceptance entry in the signed app. No disk profile, system
    // proxy, DNS publication, or user-supplied YAML enters this runtime.
    static func verifySingleTarget() async -> Never {
        guard getuid() != 0, let line = readLine() else { exit(64) }
        let args = line.split(separator: " ")
        guard args.count == 5, let grant = UUID(uuidString: String(args[0])),
              let port = Int(args[1]), let proxy = Int(args[2]),
              let resolver = Int(args[3]), let direct = Int(args[4]),
              Set([port, proxy, resolver, direct]).count == 4,
              [port, proxy, resolver, direct].allSatisfy({ (1024...65535).contains($0) }) else { exit(64) }
        let dns = DNSProcess()
        var upstream = DNSServer("fixture", "Loopback", "127.0.0.1:\(resolver)")
        upstream.transport = "UDP"
        var config = DNSSettings()
        config.servers = [upstream]
        config.scope = "core"
        config.strategy = "custom"
        config.primary = [upstream.id]
        config.direct = upstream.id
        config.node = upstream.id
        config.foreign = ""
        config.domestic = []
        config.bootstrap = ""
        config.plaintext = true
        config.ipv6 = false
        let authority = TUNGrant(id: grant, scope: CommandLine.arguments.dropFirst() == ["-DualTargetTUN"] ? .dualTarget : .singleTarget)
        let runtime = RuntimeSession(bridge: bundledBridge(root: nil, tunGrant: (authority, dns, config, DNSNetwork())))
        do {
            var library = PersonalLibrary()
            library.servers = [.init(yaml: "{name: Loopback, type: socks5, server: node.example.org, port: \(proxy), udp: true}")]
            var rule = PersonalRule()
            rule.name = "Local"
            rule.addresses = ["127.0.0.1"]
            rule.ports = String(direct)
            rule.transport = .tcp
            rule.exit = .direct
            library = try library.replacingRules([rule])
            let catalog = try PersonalCatalog(library, document: PersonalEditor.document(library))
            let selection = ProxySelection(profile: "", groups: [], state: .init())
            let route = GlobalRoute(selection: selection, sources: [], library: catalog,
                                    primary: nil, pin: catalog.servers.first?.id)
            let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil,
                library: library, personal: catalog, paused: false, mode: .global)
            var settings = AppSettings()
            settings.kernel.ipv6 = false
            settings.proxy.mixedPort = .init(enabled: true, port: port)
            let input = RuntimeConfiguration(configuration: plan, documents: [:], library: library,
                                             settings: settings, target: .tun(authority))
            let status = try await runtime.apply(input)
            guard status.session == grant else { throw RuntimeFailure.mismatch }
            try FileHandle.standardOutput.write(contentsOf: Data("routed-v3\n".utf8))
            let command = readLine()
            if command == "drop-dns" { await dns.stop() }
            if command == "revoked" || command == "drop-dns" {
                // Kernel detach can precede delivery of Process.terminationHandler.
                let deadline = ContinuousClock.now + .seconds(2)
                while await runtime.status != nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard await runtime.status == nil else { throw RuntimeFailure.mismatch }
                await runtime.stop()
                exit(0)
            }
            guard command == "stop", try await runtime.sample().status.session == grant else {
                throw RuntimeFailure.failed
            }
            await runtime.stop()
            exit(0)
        } catch {
            await runtime.stop()
            exit(1)
        }
    }
}
#endif
