import Foundation
import Observation
import WaylineDomain

public struct PortDraft: Equatable {
    public var enabled: Bool
    public var text: String

    public init(_ port: ProxyPort) {
        enabled = port.enabled
        text = String(port.port)
    }

    public func value() throws -> ProxyPort {
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(text),
              (1...65535).contains(port) else { throw ProxyError.range }
        return ProxyPort(enabled: enabled, port: port)
    }
}

@Observable @MainActor
public final class ProxyEditor {
    public let store: SettingsStore
    public var mixed: PortDraft
    public var http: PortDraft
    public var socks: PortDraft
    public var allowLan: Bool {
        didSet { if !allowLan { confirmedRemoval = nil } }
    }
    private var confirmedRemoval: UUID?

    public var requiresRemovalConfirmation: Bool {
        allowLan && !hasLogin && store.settings.proxy.credentialID != confirmedRemoval
    }

    public func editLogin(_ value: ProxyLogin?, confirmed: Bool = false) {
        newLogin = value
        credentialID = nil
        confirmedRemoval = confirmed && value == nil ? store.settings.proxy.credentialID : nil
    }

    public var loginTitle: String {
        guard loginChanged else { return store.credentialStatus.title }
        guard hasLogin else { return String(localized: "待关闭 · 未保存", table: "Settings") }
        if store.settings.proxy.credentialID == nil { return String(localized: "待启用 · 未保存", table: "Settings") }
        return store.credentialStatus.problem == nil ? String(localized: "已修改 · 未保存", table: "Settings") : String(localized: "待修复 · 未保存", table: "Settings")
    }

    public var keepLocal: Bool
    public var credentialID: UUID?
    public var newLogin: ProxyLogin?

    public init(store: SettingsStore) {
        self.store = store
        let proxy = store.settings.proxy
        mixed = PortDraft(proxy.mixedPort)
        http = PortDraft(proxy.httpPort)
        socks = PortDraft(proxy.socksPort)
        allowLan = proxy.allowLan
        keepLocal = proxy.keepRunningWhenDisabled
        credentialID = proxy.credentialID
    }

    public var listeners: ListenerPorts? {
        guard let value = try? candidate(forSave: true) else { return nil }
        return ListenerPorts(value)
    }

    public func saveWarnings(for plan: ListenerPorts) async -> [String] {
        guard plan.differsFrom(ListenerPorts(store.settings.proxy)) else { return [] }
        return await store.inspectPorts(plan, suggest: true)?.issues ?? []
    }

    public var loginChanged: Bool { credentialID != store.settings.proxy.credentialID || newLogin != nil }

    public var sharingChanged: Bool {
        let saved = store.settings.proxy
        return loginChanged || allowLan != saved.allowLan || listeners?.differsFrom(ListenerPorts(saved)) != false
    }

    public var hasLogin: Bool { credentialID != nil || newLogin != nil }

    public func load(_ proxy: ProxySettings) {
        mixed = PortDraft(proxy.mixedPort)
        http = PortDraft(proxy.httpPort)
        socks = PortDraft(proxy.socksPort)
        allowLan = proxy.allowLan
        keepLocal = proxy.keepRunningWhenDisabled
        credentialID = proxy.credentialID
        newLogin = nil
        confirmedRemoval = nil
    }

    public var savePlan: ListenerPorts? {
        (try? candidate(forSave: true)).map(ListenerPorts.init)
    }

    public func candidate(forSave: Bool = false) throws -> ProxySettings {
        let old = forSave ? store.settings.proxy : nil
        func port(_ field: PortDraft, _ saved: ProxyPort?) throws -> ProxyPort {
            if let saved, field == PortDraft(saved) { return saved }
            return try field.value()
        }
        var proxy = ProxySettings()
        proxy.mixedPort = try port(mixed, old?.mixedPort)
        proxy.httpPort = try port(http, old?.httpPort)
        proxy.socksPort = try port(socks, old?.socksPort)
        proxy.allowLan = allowLan
        proxy.keepRunningWhenDisabled = keepLocal
        proxy.credentialID = credentialID
        try proxy.validate(preserving: old)
        return proxy
    }

    public var changed: Bool { differs(from: store.settings.proxy) }
    public var isDefault: Bool { !differs(from: ProxySettings()) }

    private func differs(from proxy: ProxySettings) -> Bool {
        return mixed != PortDraft(proxy.mixedPort) || http != PortDraft(proxy.httpPort)
            || socks != PortDraft(proxy.socksPort) || allowLan != proxy.allowLan
            || keepLocal != proxy.keepRunningWhenDisabled
            || credentialID != proxy.credentialID || newLogin != nil
    }

    func invalidPort(forSave: Bool = false) -> SettingID {
        let old = store.settings.proxy
        var proxy = old
        for (id, draft, key) in [(SettingID.mixed, mixed, \ProxySettings.mixedPort),
                                  (.http, http, \.httpPort), (.socks, socks, \.socksPort)] {
            if forSave && draft == PortDraft(old[keyPath: key]) { continue }
            guard let port = try? draft.value() else { return id }
            proxy[keyPath: key] = port
        }
        proxy.allowLan = allowLan
        proxy.keepRunningWhenDisabled = keepLocal
        return proxy.problems(preserving: forSave ? old : nil).first?.0 ?? .ports
    }

    public var problem: String? {
        do { _ = try candidate(forSave: true); return nil }
        catch { return error.localizedDescription }
    }

    public func save() {
        guard let value = try? candidate(forSave: true) else { return }
        if store.saveProxy(value, newLogin: newLogin) { load(store.settings.proxy) }
    }
}
