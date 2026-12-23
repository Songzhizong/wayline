import Foundation
import Observation
import WaylineDomain

public struct ProxyNetworkService: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

@MainActor @Observable
public final class SystemProxyEditor {
    public let store: SettingsStore
    public var draft: SystemProxySettings
    public private(set) var services: [ProxyNetworkService] = []
    private let discover: @Sendable () throws -> [ProxyNetworkService]

    public init(store: SettingsStore, discover: @escaping @Sendable () throws -> [ProxyNetworkService]) {
        self.store = store
        self.discover = discover
        draft = store.settings.systemProxy
    }

    public private(set) var serviceIDs: Set<String>?
    @ObservationIgnored private var generation = 0

    public func refresh() {
        generation += 1
        apply(try? discover())
    }

    public func refreshInBackground() async {
        generation += 1
        let request = generation
        let items = await Task.detached(priority: .utility) { [discover] in try? discover() }.value
        guard request == generation, !Task.isCancelled else { return }
        apply(items)
    }

    private func apply(_ items: [ProxyNetworkService]?) {
        if services != items ?? [] { services = items ?? [] }
        let ids = items.map { Set($0.map(\.id)) }
        if serviceIDs != ids { serviceIDs = ids }
    }

    public var changed: Bool {
        draft != store.settings.systemProxy
    }

    public var missing: [String] {
        guard let serviceIDs else { return [] }
        return draft.serviceIDs.filter { !serviceIDs.contains($0) }
    }

    public var issue: String? {
        issue(ports: store.settings.proxy)
    }

    func issue(ports: ProxySettings) -> String? {
        if let issue = draft.issue(ports: ports) { return issue }
        return serviceIssue
    }

    var serviceIssue: String? {
        if !draft.automatic && serviceIDs == nil { return String(localized: "无法确认网络服务，请刷新后重试。", table: "Settings") }
        if !draft.automatic && missing.count == draft.serviceIDs.count { return String(localized: "选中的网络服务均不可用，请重新选择。", table: "Settings") }
        return nil
    }

    public func load(_ value: SystemProxySettings) {
        draft = value
    }

    public func save() {
        guard issue == nil else { return }
        store.update { $0.systemProxy = draft }
    }
}
