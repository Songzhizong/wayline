import Foundation
import Observation
import WaylineDomain
import WaylineRuntimeAPI

enum ExitLookupPath: Equatable, Sendable {
    case system
    case kernel(UUID)
}

typealias ExitFetch = @Sendable (ExitQuery, ExitLookupPath) async throws -> ExitReply

private final class NoExitRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension AppEnvironment {
    static func exitFetch(_ runtime: any RuntimeService,
                          system: @escaping @Sendable (ExitQuery) async throws -> ExitReply = systemExit) -> ExitFetch {
        { query, path in
            try Task.checkCancellation()
            switch path {
            case .system: return try await system(query)
            case .kernel(let revision): return try await runtime.exitLookup(query, revision: revision)
            }
        }
    }

    private static func systemExit(_ query: ExitQuery) async throws -> ExitReply {
        guard let url = query.url else { throw RuntimeFailure.unavailable }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config, delegate: NoExitRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("Wayline/1.0", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RuntimeFailure.unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw RuntimeFailure.unavailable }
            data.append(byte)
        }
        return ExitReply(data, route: String(localized: "系统网络"))
    }

    static let sampleExit: ExitFetch = { query, _ in
        let data: String
        switch query {
        case .address: data = #"{"ip":"203.0.113.42","country_code":"JP","organization":"Example Networks","asn":64500}"#
        case .quality(.locate, _):
            data = #"{"company":{"type":"isp","name":"Example Networks"},"asn":{"asn":64500},"privacy":{"is_vpn":false,"is_proxy":false,"is_tor":false,"is_abuser":false}}"#
        case .quality(.query, _):
            data = #"{"isp":{"org":"Example Networks","asn":64500},"risk":{"is_mobile":false,"is_datacenter":false,"is_vpn":false,"is_proxy":true,"is_tor":false}}"#
        case .quality(.check, _):
            data = #"{"status":"ok","203.0.113.42":{"network":{"type":"Residential","organisation":"Example Networks","asn":64500},"detections":{"vpn":false,"proxy":false,"tor":false,"scraper":false}}}"#
        default: throw RuntimeFailure.unavailable
        }
        return ExitReply(Data(data.utf8))
    }
}

@MainActor @Observable
final class ExitInspection {
    struct Key: Equatable {
        let path: ExitLookupPath?
        let enabled: Bool
        var ready: Bool { path != nil }
        let refresh: Int
        var network = 0
    }

    private struct Report {
        let quality: ExitQuality
        let checked: Date
        var retry: Date?
        var expires: Date {
            retry ?? checked.addingTimeInterval(quality.score == nil ? 300 : 72 * 3600)
        }
    }

    var fetch = AppEnvironment.sampleExit
    var refresh = 0
    private(set) var network = 0
    private(set) var address: ExitAddress?
    private(set) var detected: Date?
    private(set) var loading = false
    private(set) var failed = false
    private var report: Report?
    var quality: ExitQuality? { report?.quality }
    var checked: Date? { report?.checked }
    var reportFailed: Bool { report?.retry != nil }

    private let now: () -> Date
    private var path: ExitLookupPath?
    @ObservationIgnored var readNetworkPath: @Sendable () -> Int? = { nil } {
        didSet { networkPath = readNetworkPath() }
    }
    @ObservationIgnored private var networkPath: Int?
    private var lastRefresh = 0
    private var nextAddress = Date.distantPast
    private var cache: [String: Report] = [:]
    @ObservationIgnored private var active: (key: Key, task: Task<Void, Never>)?

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    // Capture and runtime changes always invalidate. Record the verified system state
    // immediately so a delayed macOS notification for that same change is a no-op.
    func invalidatePath(onlyIfChanged: Bool = false) {
        let current = readNetworkPath()
        if onlyIfChanged && (current == nil || current == networkPath) { return }
        networkPath = current
        resetAddress()
        network += 1
    }

    func disable() {
        resetAddress()
        cache.removeAll()
    }

    private func resetAddress() {
        active?.task.cancel()
        active = nil
        loading = false
        failed = false
        address = nil
        detected = nil
        report = nil
        nextAddress = .distantPast
    }

    private var nextCheck: Date {
        guard !failed, address != nil else { return nextAddress }
        return min(nextAddress, report?.expires ?? .distantPast)
    }

    // SwiftUI owns this loop only while the card is visible.
    func monitor(_ key: Key) async {
        while !Task.isCancelled && key.network == network {
            await load(key)
            guard key.enabled, key.ready, key.network == network, !Task.isCancelled else { return }
            let delay = max(0, nextCheck.timeIntervalSince(now()))
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    func load(_ key: Key) async {
        guard !Task.isCancelled, key.network == network else { return }
        guard key.enabled else { disable(); return }
        if path != key.path {
            resetAddress()
            path = key.path
        }
        guard let path = key.path else { return }
        if let active, active.key == key, !active.task.isCancelled {
            await active.task.value
            return
        }
        let force = key.refresh != lastRefresh
        guard force || now() >= nextCheck else { return }
        lastRefresh = key.refresh
        active?.task.cancel()
        loading = true
        let task = Task { await self.update(path, force: force) }
        active = (key, task)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if active?.task == task {
            active = nil
            loading = false
        }
    }

    private func update(_ path: ExitLookupPath, force: Bool) async {
        guard !Task.isCancelled else { return }
        let fetch = fetch
        if force || now() >= nextAddress {
            let reply = try? await fetch(.address, path)
            guard !Task.isCancelled else { return }
            guard let reply, let value = ExitAddress(reply) else {
                failed = true
                nextAddress = now().addingTimeInterval(60)
                return
            }
            let date = now()
            failed = false
            detected = date
            nextAddress = date.addingTimeInterval(300)
            if address?.ip != value.ip {
                cache = cache.filter { $0.value.expires > date }
                report = cache[value.ip]
            }
            address = value
        }
        guard let ip = address?.ip else { return }
        if !force, let report, report.expires > now() { return }
        let reports = await withTaskGroup(of: ExitReport.self) { group in
            for source in ExitSource.allCases where source != .fallback {
                group.addTask {
                    let reply = try? await fetch(.quality(source, ip), path)
                    return ExitReport(source, ip: ip, data: reply?.data)
                }
            }
            var values = [ExitSource: ExitReport]()
            for await report in group { values[report.id] = report }
            return ExitSource.allCases.compactMap { values[$0] }
        }
        guard !Task.isCancelled else { return }
        var result = ExitQuality(reports)
        if result.score == nil {
            let extra = try? await fetch(.quality(.fallback, ip), path)
            guard !Task.isCancelled else { return }
            result = ExitQuality(reports + [ExitReport(.fallback, ip: ip, data: extra?.data)])
        }
        let date = now()
        var updated = Report(quality: result, checked: date)
        if result.reports.allSatisfy(\.failed), var previous = report, previous.quality.score != nil {
            previous.retry = date.addingTimeInterval(300)
            updated = previous
        }
        cache = cache.filter { $0.value.expires > date }
        if cache.count >= 64, cache[ip] == nil,
           let oldest = cache.min(by: { $0.value.checked < $1.value.checked }) {
            cache.removeValue(forKey: oldest.key)
        }
        cache[ip] = updated
        report = updated
    }
}
