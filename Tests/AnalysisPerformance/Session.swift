// Appended to a disposable copy of LocalProxy.swift by build-analysis-performance.sh.
// Exercise the shipping sampler and AppSession without installation or network takeover.
import SwiftUI
import WaylinePersistence
import WaylineRuntime
import WaylineMock

@main @MainActor
enum PerformanceSession {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do { try await run() }
            catch { emit("FAILED \(type(of: error))"); exit(1) }
            exit(0)
        }
        app.run()
    }

    static func emit(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, let port = Int(args[1]), port > 1024, port <= 65535 else { exit(64) }
        let runtime = AppEnvironment.bundledRuntime(root: nil)
        var environment = AppEnvironment(runtime: runtime,
            service: NodeService(nodes: [], repository: MemoryFavorites(), engine: runtime), subscriptions: [])
        #if !BEFORE_ANALYSIS
        let history = TrafficHistory(root: URL(fileURLWithPath: args[3]))
        environment.history = history
        #endif
        let session = AppSession(environment: environment)
        guard let local = session.overview.local, local.capture == nil else { exit(65) }
        #if !BEFORE_ANALYSIS
        var preferences = TrafficPreferences()
        preferences.enabled = args[2] != "off"
        preferences.websites = args[2] == "details"
        await session.traffic.change(preferences)
        guard !session.traffic.failed else { exit(66) }
        var window: NSWindow?
        #endif
        try await local.startPerformanceSession(port)
        try await Task.sleep(for: .seconds(2))
        emit("READY")
        while let command = await Task.detached(operation: { readLine() }).value {
            if command == "stop" { break }
            // Keep MainWindow linked in both WMO binaries even in closed-window runs.
            if command == "dashboard" {
                let view = NSHostingController(rootView: MainWindow(session: session).waylineTheme(.standard))
                let panel = NSWindow(contentViewController: view)
                panel.isReleasedWhenClosed = false
                panel.orderFrontRegardless()
                try await Task.sleep(for: .seconds(2))
                panel.close()
            }
            #if !BEFORE_ANALYSIS
            if command == "close" {
                guard let panel = window, panel.isVisible, panel.occlusionState.contains(.visible),
                      !session.panel.activity.closed else { exit(69) }
                panel.close()
                window = nil
                // Do not issue a new report after the page releases its read cache.
                emit("TOTAL 0 0 0 0 0 0")
                continue
            } else if let tab = AnalysisTab.allCases.first(where: { String(describing: $0) == command }) {
                session.analysis.open(tab.field)
                session.analysis.query.period = .fourWeeks
                if window == nil {
                    let host = NSHostingController(rootView: MainWindow(session: session, initialPage: .analysis).waylineTheme(.standard))
                    host.sizingOptions = []
                    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 760),
                                         styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
                    panel.isReleasedWhenClosed = false
                    panel.contentViewController = host
                    panel.center()
                    panel.orderFrontRegardless()
                    window = panel
                }
            }
            if session.traffic.failed || (preferences.enabled && session.traffic.epoch == nil) { exit(67) }
            let end = Date()
            let report = try await history.report(from: end.addingTimeInterval(-2 * 86400), to: end, now: end)
            let row = report.rows.first
            let stats = "\(row?.uploaded ?? 0) \(row?.downloaded ?? 0) \(row?.connections ?? 0) \(report.gaps.count)"
            #else
            let stats = "0 0 0 0"
            #endif
            guard local.status != nil else { exit(68) }
            emit("TOTAL \(local.totals.up) \(local.totals.down) \(stats)")
        }
        await local.stop()
    }
}

extension LocalProxy {
    fileprivate func startPerformanceSession(_ port: Int) async throws {
        let selection = ProxySelection(profile: "", groups: [], state: .init())
        let route = GlobalRoute(selection: selection, sources: [], library: nil, primary: nil, pin: nil)
        let library = PersonalLibrary()
        let plan = try ConfigurationComposer.compose(route: route, preview: nil, rules: nil,
            library: library, personal: nil, paused: true, mode: .direct)
        var settings = AppSettings()
        settings.proxy.mixedPort = .init(enabled: true, port: port)
        settings.proxy.allowLan = false
        let input = RuntimeConfiguration(configuration: plan, documents: [:], library: library,
            settings: settings, target: .localOnly)
        status = try await engine.apply(input, profile: "", labels: [:], restart: false)
        monitor = Task { [weak self] in await self?.watch() }
    }
}
