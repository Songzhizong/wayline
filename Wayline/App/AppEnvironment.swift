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
    var dnsFiles: DNSFiles?
    var dnsHelper: HelperClient?
    var installation: AppInstallation?
    var capture: SystemCapture?
    var runtime: (any RuntimeService)?
    var inspectExit: ExitFetch = sampleExit
    var exitPath: @Sendable () -> Int? = { nil }
    var makeDNSMeasurement: @Sendable (RuntimeConfiguration) async throws -> DNSMeasurement = {
        try await AppEnvironment.bundledBridge(root: nil).dnsMeasurement($0)
    }
    var makeMeasurement: @Sendable (RuntimeConfiguration, [String: String]) async throws -> NodeMeasurement = {
        try await AppEnvironment.bundledBridge(root: nil).measurement($0, aliases: $1)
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
    var probeServer: ServerProbe.Run = { _, _ in ServerProbe(.reachable) }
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
        let verifier = bundledBridge(root: nil)
        let country = CountryDatabase(root: paths.root, resources: Bundle.main.resourceURL,
                                      validate: verifier.validateCountry)
        let helper = HelperClient(perform: ServiceInstaller.perform)
        let capture = SystemCapture(client: helper)
        var bridge = bundledBridge(root: paths.root, loadCountry: { country.snapshot() })
        bridge.beforeListenerStop = { await capture.suspend() }
        let runtime = RuntimeSession(bridge: bridge)
        return Self(dnsFiles: DNSFiles(root: paths.root), dnsHelper: helper, installation: AppInstallation.live(paths.root, helper: helper), capture: capture, runtime: runtime, inspectExit: exitFetch(runtime),
                    exitPath: MacLANAddresses.exitPath, service: NodeService(nodes: [],
                                         repository: JSONFavorites(directory: paths.data),
                                         engine: runtime),
                    lanAddresses: MacLANAddresses(),
                    portChecker: MacPortAvailabilityChecker(),
                    probeServer: ServerProbe.connect,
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
                return try library.replacingRules([web, local, exception] + library.rules)
            }
        }
        if CommandLine.arguments.contains("-OpenConnections") {
            environment.previewLibrary = MockConnections.previewLibrary
            environment.makeConnections = { MockConnections(preview: true) }
        }
        if CommandLine.arguments.contains("-PreviewProxyProviders") {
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
        bridge.beforeListenerStop = { await capture?.suspend() }
        let engine = RuntimeSession(bridge: bridge)
        return Self(capture: capture, runtime: engine, service: NodeService(nodes: [], repository: MemoryFavorites(), engine: engine),
                    portChecker: MacPortAvailabilityChecker(), subscriptions: [])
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

    private static func bundledBridge(root: URL?, loadCountry: @escaping @Sendable () -> Data? = { nil }) -> MihomoBridge {
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        let digest = (try? Data(contentsOf: contents.appending(path: "Resources/Core.sha256"))) ?? Data()
        return MihomoBridge(executable: contents.appending(path: "Helpers/WaylineCore"),
                                  expectedSHA256: digest, lockDirectory: root, loadCountry: loadCountry)
    }
}
