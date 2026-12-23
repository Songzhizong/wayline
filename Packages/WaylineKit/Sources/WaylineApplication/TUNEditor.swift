import Foundation
import Observation
import WaylineDomain

@Observable @MainActor
public final class TUNEditor {
    public let store: SettingsStore
    public var draft: TUNSettings
    public var mtu: String
    public var included: String
    public var excluded: String

    public init(store: SettingsStore) {
        self.store = store
        let value = store.settings.tun
        draft = value
        mtu = String(value.mtu)
        included = value.routeAddress.joined(separator: "\n")
        excluded = value.routeExcludeAddress.joined(separator: "\n")
    }

    public var changed: Bool { differs(from: store.settings.tun) }
    public var isDefault: Bool { !differs(from: TUNSettings()) }

    private func differs(from saved: TUNSettings) -> Bool {
        // Compare text-backed fields by their raw input, not the last loaded values.
        var parameters = draft
        parameters.mtu = saved.mtu
        parameters.routeAddress = saved.routeAddress
        parameters.routeExcludeAddress = saved.routeExcludeAddress
        return parameters != saved || mtu != String(saved.mtu)
            || included != saved.routeAddress.joined(separator: "\n")
            || excluded != saved.routeExcludeAddress.joined(separator: "\n")
    }

    public func load(_ value: TUNSettings) {
        draft = value
        mtu = String(value.mtu)
        included = value.routeAddress.joined(separator: "\n")
        excluded = value.routeExcludeAddress.joined(separator: "\n")
    }

    public var issue: String? {
        do { _ = try validated() }
        catch { return error.localizedDescription }
        return nil
    }

    func validated(forSave: Bool = false) throws -> TUNSettings {
        try draft.validated(mtuText: mtu, included: included, excluded: excluded, preserving: forSave ? store.settings.tun : nil)
    }

    public func save() {
        guard let value = try? validated(forSave: true) else { return }
        store.update { $0.tun = value }
        if store.settings.tun == value { load(value) }
    }
}
