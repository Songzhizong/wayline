import Foundation
import OSLog
import SystemConfiguration

/// Used only by the serialized transaction executor. Each lock owns a fresh
/// preferences session so abandoning a failed batch cannot leak staged writes.
public final class MacProxyBackend: ProxyBackend {
    private var preferences: SCPreferences?
    private var stagingFailed = false
    private let type = kSCNetworkProtocolTypeProxies
    private static let unavailable = ProxyTransactionError.unavailable

    public init() {}

    // Capture the thread-local SystemConfiguration status before cleanup can replace it.
    private static func failed(_ operation: StaticString, _ failure: ProxyTransactionError = .unavailable) -> ProxyTransactionError {
        let code = SCError()
        let reason = String(cString: SCErrorString(code))
        proxyTransactionLog.error("SystemConfiguration \(operation, privacy: .public) failed code=\(code, privacy: .public) reason=\(reason, privacy: .public)")
        return failure
    }

    private static func open() throws -> SCPreferences {
        guard let value = SCPreferencesCreate(nil, "Wayline" as CFString, nil) else { throw failed("SCPreferencesCreate") }
        return value
    }

    public func lock() throws {
        guard preferences == nil else { throw ProxyTransactionError.busy }
        let value = try Self.open()
        guard SCPreferencesLock(value, false) else { throw Self.failed("SCPreferencesLock", .busy) }
        stagingFailed = false
        preferences = value
    }

    public func unlock() {
        guard let preferences else { return }
        SCPreferencesUnlock(preferences)
        self.preferences = nil
    }

    private static func candidates(_ preferences: SCPreferences) throws -> [(id: String, name: String)] {
        guard let location = SCNetworkSetCopyCurrent(preferences) else { throw failed("SCNetworkSetCopyCurrent") }
        guard let services = SCNetworkSetCopyServices(location) as? [SCNetworkService] else {
            throw failed("SCNetworkSetCopyServices")
        }
        return services.compactMap { service in
            guard SCNetworkServiceGetEnabled(service),
                  let id = SCNetworkServiceGetServiceID(service) as String?,
                  let device = SCNetworkServiceGetInterface(service),
                  let type = SCNetworkInterfaceGetInterfaceType(device),
                  let bsd = SCNetworkInterfaceGetBSDName(device) as String?,
                  physical(type, bsd: bsd) else { return nil }
            return (id, SCNetworkServiceGetName(service) as String? ?? bsd)
        }
    }

    static func physical(_ type: CFString, bsd: String) -> Bool {
        type == kSCNetworkInterfaceTypeIEEE80211 || type == kSCNetworkInterfaceTypeWWAN ||
            (type == kSCNetworkInterfaceTypeEthernet && bsd.hasPrefix("en"))
    }

    public static func currentServices() throws -> [(id: String, name: String)] {
        try candidates(open()).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func selection(available: Set<String>, primary: [String], manual: [String]?) -> [String] {
        guard let current = primary.first(where: available.contains) else { return [] }
        guard let manual else { return [current] }
        let selected = available.intersection(manual)
        // A saved setting on an inactive interface alone is not a live takeover.
        return selected.contains(current) ? selected.sorted() : []
    }

    private func primaryServices() throws -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "Wayline" as CFString, nil, nil)
        else { throw Self.failed("SCDynamicStoreCreate") }
        let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
        guard let states = SCDynamicStoreCopyMultiple(store, keys as CFArray, nil) as? [String: [String: Any]]
        else { throw Self.failed("SCDynamicStoreCopyMultiple") }
        return keys.compactMap { states[$0]?["PrimaryService"] as? String }
    }

    public struct Environment: Sendable {
        public let primary: String?
        public let services: Int
        public let selected: Int
        public let conflict: Bool
    }

    /// Read-only inspection for diagnostics and conflict recovery. No preference lock, writes, or endpoint disclosure.
    public static func inspect(manual: [String]?) throws -> Environment {
        let preferences = try open()
        let candidates = try candidates(preferences)
        let backend = MacProxyBackend()
        let available = Set(candidates.map(\.id))
        let primary = try backend.primaryServices()
        let ids = selection(available: available, primary: primary, manual: manual)
        guard let state = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { throw failed("SCDynamicStoreCopyProxies") }
        backend.preferences = preferences
        var conflict = ProxySnapshot.hasConflict(state)
        for id in ids {
            guard let snapshot = try backend.read(id) else { throw unavailable }
            if ProxySnapshot.hasConflict(snapshot.configuration ?? [:]) { conflict = true }
        }
        return Environment(primary: primary.first(where: available.contains) ?? primary.first,
                           services: candidates.count, selected: ids.count, conflict: conflict)
    }

    public func preflight() throws -> [String: Any] {
        #if DEBUG
        // Also refuse a suspended release transaction while holding the SC lock.
        var info = stat()
        guard lstat("/Library/Wayline/Recovery/recovery.plist", &info) != 0, errno == ENOENT
        else { throw ProxyTransactionError.conflict }
        #endif
        guard let state = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { throw Self.unavailable }
        return state
    }

    public func targets(_ plan: ProxyPlan) throws -> [String] {
        guard let preferences else { throw Self.unavailable }
        let candidates = try Self.candidates(preferences)
        let primary = try primaryServices()
        return try Self.targets(available: Set(candidates.map(\.id)), primary: primary, plan: plan)
    }

    static func targets(available: Set<String>, primary: [String], plan: ProxyPlan) throws -> [String] {
        if let required = plan.requiredPrimary, primary.first(where: available.contains) != required {
            throw ProxyTransactionError.targetsChanged
        }
        let ids = Self.selection(available: available, primary: primary, manual: plan.services)
        // A primary outside the selected scope is not a disconnected network.
        guard !ids.isEmpty || primary.isEmpty else { throw Self.unavailable }
        return ids
    }

    // Recovery also needs the old location. Never resolve by display name or
    // BSD interface, which can be reused by an unrelated service.
    private func service(_ id: String) throws -> SCNetworkService? {
        guard let preferences, let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService]
        else { throw Self.failed("SCNetworkServiceCopyAll") }
        return services.first { SCNetworkServiceGetServiceID($0) as String? == id }
    }

    public func read(_ service: String) throws -> ProxySnapshot? {
        guard let network = try self.service(service) else { return nil }
        guard let protocols = SCNetworkServiceCopyProtocols(network) as? [SCNetworkProtocol]
        else { throw Self.failed("SCNetworkServiceCopyProtocols") }
        guard let proxy = protocols.first(where: { SCNetworkProtocolGetProtocolType($0) == type }) else {
            return ProxySnapshot(present: false, enabled: false, configuration: nil)
        }
        let raw = SCNetworkProtocolGetConfiguration(proxy)
        var configuration = raw as? [String: Any]
        guard raw == nil || configuration != nil else { throw Self.unavailable }
        // Enabled is independently managed via SCNetworkProtocolSetEnabled.
        configuration?.removeValue(forKey: kSCResvInactive as String)
        return ProxySnapshot(present: true, enabled: SCNetworkProtocolGetEnabled(proxy), configuration: configuration)
    }

    public func write(_ snapshot: ProxySnapshot, service: String) throws {
        guard let network = try self.service(service) else { throw Self.unavailable }
        let existing = SCNetworkServiceCopyProtocol(network, type)
        if !snapshot.present {
            guard existing == nil || SCNetworkServiceRemoveProtocolType(network, type) else { throw Self.failed("SCNetworkServiceRemoveProtocolType") }
            return
        }
        // A failed update after adding the protocol or setting its dictionary
        // must not be committed alongside a successful change on another service.
        guard !stagingFailed else { throw Self.unavailable }
        stagingFailed = true
        guard existing != nil || SCNetworkServiceAddProtocolType(network, type) else {
            throw Self.failed("SCNetworkServiceAddProtocolType")
        }
        guard let proxy = SCNetworkServiceCopyProtocol(network, type) else { throw Self.failed("SCNetworkServiceCopyProtocol") }
        guard SCNetworkProtocolSetConfiguration(proxy, snapshot.configuration.map { $0 as CFDictionary }) else {
            throw Self.failed("SCNetworkProtocolSetConfiguration")
        }
        guard SCNetworkProtocolSetEnabled(proxy, snapshot.enabled) else { throw Self.failed("SCNetworkProtocolSetEnabled") }
        stagingFailed = false
    }

    public func commit() throws {
        guard !stagingFailed, let preferences else { throw Self.unavailable }
        guard SCPreferencesCommitChanges(preferences) else { throw Self.failed("SCPreferencesCommitChanges") }
        guard SCPreferencesApplyChanges(preferences) else { throw Self.failed("SCPreferencesApplyChanges") }
        SCPreferencesSynchronize(preferences)
    }

    public func restored(_ plan: ProxyPlan, services: [String]) throws -> Bool {
        // If the location changed, the new primary may belong to another tool.
        guard !Set(try primaryServices()).isDisjoint(with: services) else { return true }
        return published { !plan.referencesEndpoint(in: $0) }
    }

    public func effective(_ plan: ProxyPlan) throws -> Bool {
        published { plan.matches($0) }
    }

    private func published(_ accepts: ([String: Any]) -> Bool) -> Bool {
        ProxyPublication.wait {
            guard let state = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
            return accepts(state)
        }
    }
}

public extension ProxyBackend {
    // Backends without a separate publication layer rely on saved readback.
    func restored(_ plan: ProxyPlan, services: [String]) throws -> Bool { true }
}
