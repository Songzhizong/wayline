import Foundation
import Observation
import WaylineDomain

@MainActor @Observable
public final class CaptureEditor {
    private let store: SettingsStore
    public let system: SystemProxyEditor
    public let tun: TUNEditor
    public var text: String
    public var bypassLAN: Bool
    public var excludeSimpleHostnames: Bool

    public init(store: SettingsStore, discover: @escaping @Sendable () throws -> [ProxyNetworkService]) {
        self.store = store
        system = SystemProxyEditor(store: store, discover: discover)
        tun = TUNEditor(store: store)
        text = store.settings.bypass.bypassList.joined(separator: "\n")
        bypassLAN = store.settings.bypass.bypassLAN
        excludeSimpleHostnames = store.settings.bypass.excludeSimpleHostnames
    }

    public var savedList: String { store.settings.bypass.bypassList.joined(separator: "\n") }

    public var changed: Bool {
        system.changed || tun.changed || bypassLAN != store.settings.bypass.bypassLAN
            || excludeSimpleHostnames != store.settings.bypass.excludeSimpleHostnames
            || text != savedList
    }

    func validated(over base: AppSettings) throws -> AppSettings {
        var value = base
        if text != base.bypass.bypassList.joined(separator: "\n") {
            value.bypass.bypassList = try BypassSettings.parse(text)
        }
        value.bypass.bypassLAN = bypassLAN
        value.bypass.excludeSimpleHostnames = excludeSimpleHostnames
        if system.changed {
            value.systemProxy = system.draft
            let saved = base.systemProxy
            let next = system.draft
            if let issue = value.parameterIssues(preserving: base).first(where: { $0.scope == .system }) {
                throw issue
            }
            let protocolsChanged = saved.http != next.http || saved.https != next.https || saved.socks != next.socks
            if (protocolsChanged || saved.protocolIssue(ports: value.proxy) == nil),
               let issue = next.protocolIssue(ports: value.proxy) {
                throw ParameterIssue(.system, String(localized: "系统代理 · ", table: "Settings") + issue, .system)
            }
            if !next.automatic && (!next.serviceIDs.isEmpty || saved.automatic || !saved.serviceIDs.isEmpty),
               let issue = system.serviceIssue {
                throw ParameterIssue(.services, String(localized: "系统代理 · ", table: "Settings") + issue, .system)
            }
        }
        if tun.changed { value.tun = try tun.validated(forSave: true) }
        return value
    }

    public var issue: String? {
        do { _ = try validated(over: store.settings) }
        catch { return error.localizedDescription }
        return nil
    }

    public func discard() {
        text = store.settings.bypass.bypassList.joined(separator: "\n")
        bypassLAN = store.settings.bypass.bypassLAN
        excludeSimpleHostnames = store.settings.bypass.excludeSimpleHostnames
        system.load(store.settings.systemProxy)
        tun.load(store.settings.tun)
    }

    public func save() {
        guard let value = try? validated(over: store.settings) else { return }
        store.update { $0 = value }
        if store.settings == value { discard() }
    }
}
