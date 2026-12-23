import Foundation
import Observation
import WaylineDomain
import WaylineApplication
import WaylineRuntimeAPI
import WaylinePersistence
import WaylineSystemProxy
import WaylineBridgeMihomo

@MainActor @Observable
final class DNSModel {
    private let files: DNSFiles?
    private let helper: HelperClient?
    private(set) weak var overview: OverviewModel?
    let makeDNSMeasurement: @Sendable (RuntimeConfiguration) async throws -> DNSMeasurement
    var outletFilters = [String: DNSOutletFilter]()
    private func updateDependencies() {
        let ids = Set(settings.servers.filter(\.enabled).map(\.route) + settings.rules.filter(\.enabled).map(\.route))
        overview?.dnsOutlets = ids.subtracting(["", "main", "direct"])
    }
    private let process = DNSProcess()
    private var task: Task<Void,Never>?
    private(set) var unreadable = false
    private var command = ""
    private(set) var settings = DNSSettings()
    private(set) var running = false
    private(set) var busy = false
    private(set) var network = DNSNetwork()
    private(set) var records: [DNSRecord] = []
    private(set) var total = 0
    private(set) var hits = 0
    private(set) var size = 0
    private(set) var trend = [Int]()
    private(set) var systemHosts = [DNSHost]()
    var notice: String?
    var preview: Bool { files == nil }
    var local: LocalProxy? { overview?.local }
    var outlets: [String:String] { local?.outlets ?? [:] }
    var routes: [String:String] {
        let primary = overview?.current?.defaultOutlet ?? "group:" + (overview?.primaryID ?? "")
        return DNSChannel.routes(Array(outlets.keys), primary: primary)
    }

    init(_ environment: AppEnvironment, overview: OverviewModel) {
        files = environment.dnsFiles
        helper = environment.dnsHelper
        self.overview = overview
        makeDNSMeasurement = environment.makeDNSMeasurement
        readSettings()
    }

    func readSettings() {
        guard let files, task == nil else { return }
        do {
            settings = try files.read()
            updateDependencies()
            unreadable = false
            notice = nil
        } catch { unreadable = true }
    }

    func reloadHosts() {
        guard !preview else { return }
        do {
            let source = try String(contentsOfFile: "/etc/hosts", encoding: .utf8)
            var index = [String:String]()
            for line in source.split(whereSeparator: \.isNewline) {
                let cols = String(line.prefix { $0 != "#" }).dnsWords
                guard let ip = cols.first, DNSSettings.ip(ip) else { continue }
                for key in cols.dropFirst() {
                    let name = DNSSettings.clean(key)
                    index[name] = [index[name],ip].compactMap { $0 }.joined(separator: " ")
                }
            }
            systemHosts = index.keys.sorted().map { name in
                var h = DNSHost()
                h.id = "readonly:" + name; h.name = name; h.addresses = index[name] ?? ""
                return h
            }
        } catch { notice = String(localized: "无法读取系统 Hosts。", table: "DNS") }
    }

    func refresh() {
        guard !preview, !unreadable, task == nil else { return }
        do { network = try MacDNS.current() }
        catch { notice = String(localized: "无法读取系统 DNS 状态。", table: "DNS") }
    }

    func save(_ draft: DNSSettings) throws {
        guard !unreadable else { throw DNSIssue(String(localized: "请先恢复损坏的 DNS 配置。", table: "DNS")) }
        if task != nil && draft.scope != settings.scope { throw DNSIssue(String(localized: "请先关闭 DNS 保护，再更改范围。", table: "DNS")) }
        var next = draft
        next.learned = Array(Set(settings.learned + draft.learned)).sorted()
        try next.validate()
        try files?.save(next)
        settings = next
        updateDependencies()
        if !settings.record { erase() }
        notice = nil
    }

    func change(_ update: (inout DNSSettings) -> Void) {
        var draft = settings
        update(&draft)
        do { try save(draft) } catch { notice = error.localizedDescription }
    }
    func clear() { if running { command = "clear" } }
    func erase() { records = []; if running { command = "erase" } }

    func toggle() {
        guard !busy, !unreadable, let helper, settings.scope != "off" else { return }
        if running { Task { await stop() }; return }
        busy = true
        notice = nil
        task = Task { await self.run(helper) }
    }

    func stop() async {
        guard let task else { return }
        busy = true
        task.cancel()
        await task.value
    }

    func snapshot() throws -> DNSNetwork {
        let value = try MacDNS.current()
        if value.conflict {
            throw DNSIssue(String(localized: "检测到 VPN 或其他服务接管了默认 DNS，已让系统继续解析。请检查 VPN 分域配置。", table: "DNS"))
        }
        return value
    }

    private func run(_ helper: HelperClient) async {
        let session = UUID(), system = settings.scope == "system"
        var published = false
        var previous: DNSSettings?
        var lastRoutes = [String:String]()
        var canary = ""
        var verified = Date.distantPast
        total = 0; hits = 0; size = 0; trend = []
        do {
            while !Task.isCancelled {
                let state = try snapshot()
                if !Set(state.protected).isSubset(of: settings.learned) {
                    var next = settings
                    next.learned += state.protected
                    try save(next)
                }
                let config = settings, paths = routes
                let starting = previous == nil
                let verify = system && (starting || state != network || Date.now.timeIntervalSince(verified) > 60)
                let update = state != network || config != previous || paths != lastRoutes
                if verify || starting { canary = UUID().uuidString.lowercased() + ".example.com" }
                var req = DNSRequest(starting ? "start" : (update ? "update" : command.isEmpty ? "stats" : command),
                                     config: config, network: state, routes: paths)
                if !update { command = "" }
                req.canary = canary
                let data = try await process.send(req)
                try Task.checkCancellation()
                guard data.port > 1023 else { throw DNSIssue(String(localized: "本地 DNS 监听失败。", table: "DNS")) }
                if system {
                    if starting {
                        var check = DNSRequest("check", config: config, network: state, routes: paths)
                        check.domain = "example.com"
                        let health = try await process.send(check)
                        guard health.ok else {
                            throw DNSIssue(String(localized: "默认 DNS 无法解析 example.com，未接管系统。请先测速，检查加密服务器和查询出口。", table: "DNS"))
                        }
                        try Task.checkCancellation()
                        guard try snapshot() == state, config == settings, paths == routes else {
                            throw DNSIssue(String(localized: "网络或配置已经变化，请重新开启保护。", table: "DNS"))
                        }
                    }
                    let pid = await process.pid
                    do {
                        try await helper.dns(session, pid: pid, port: data.port)
                        published = true
                    } catch {
                        if let reason = error as? HelperFailure, reason == .timeout || reason == .unavailable { published = true }
                        throw error
                    }
                    if verify {
                        try await Task.sleep(for: .milliseconds(450))
                        guard await MacDNS.verify(canary) else {
                            throw DNSIssue(String(localized: "系统查询未通过 Wayline，已停止接管。请检查其他 DNS 工具或配置描述文件。", table: "DNS"))
                        }
                        verified = .now
                    }
                }
                try Task.checkCancellation()
                network = state; previous = config; lastRoutes = paths
                if settings.record && command != "erase" {
                    records = Array(((data.records ?? []).reversed() + records).prefix(2000))
                    if settings.retention > 0 {
                        let cutoff = Int(Date.now.timeIntervalSince1970 - Double(settings.retention)) * 1000
                        records.removeAll { $0.time < cutoff }
                    }
                }
                trend = Array((trend + [max(0, data.count - total)]).suffix(60))
                total = data.count; hits = data.hits; size = data.size
                running = true; busy = false
                try await Task.sleep(for: .seconds(2))
            }
        } catch {
            if !Task.isCancelled { notice = Self.describe(error) }
        }
        busy = true; running = false
        if published {
            do { try await helper.dns(session, pid: 0, port: 0) }
            catch { notice = (notice ?? "") + String(localized: " 未确认系统服务已撤销配置，租约到期后会自动释放。", table: "DNS") }
        }
        await process.stop()
        size = 0; command = ""; busy = false; task = nil
    }

    private static func describe(_ error: Error) -> String {
        if error is DNSIssue || error is HelperFailure { return error.localizedDescription }
        return String(localized: "无法启动或更新 DNS，请检查配置、内核签名和系统服务版本。", table: "DNS")
    }

    func probe(_ value: String, kind: String = "A", servers: [DNSServer], https: Bool = false,
               draft: DNSSettings? = nil) async throws -> [DNSRecord] {
        let name = DNSSettings.clean(value)
        guard !preview else { throw DNSIssue(String(localized: "模拟模式未接管网络，无法执行真实查询。", table: "DNS")) }
        guard DNSSettings.domain(name), name.contains(".") else { throw DNSIssue(String(localized: "请输入完整域名。", table: "DNS")) }
        let state = try snapshot()
        let cfg = draft ?? settings
        try cfg.validate()
        var request = DNSRequest("probe", config: cfg, network: state, routes: routes)
        request.domain = name; request.kind = kind; request.tests = servers; request.https = https
        let worker = DNSProcess()
        do {
            let result = try await worker.send(request)
            await worker.stop()
            guard let rows = result.records, !rows.isEmpty else { throw DNSIssue(String(localized: "没有可用的测试结果。", table: "DNS")) }
            return rows
        } catch {
            await worker.stop()
            throw DNSIssue(Self.describe(error))
        }
    }
}
