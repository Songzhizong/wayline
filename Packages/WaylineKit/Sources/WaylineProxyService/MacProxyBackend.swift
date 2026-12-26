import Foundation
import SystemConfiguration

/// Used only by the serialized transaction executor. Each lock owns a fresh
/// preferences session so abandoning a failed batch cannot leak staged writes.
public final class MacProxyBackend: ProxyBackend {
    private var preferences: SCPreferences?
    private var stagingFailed = false
    private let type = kSCNetworkProtocolTypeProxies
    private static let unavailable = ProxyTransactionError.unavailable

    public init() {}

    private static func open() throws -> SCPreferences {
        guard let value = SCPreferencesCreate(nil, "Wayline" as CFString, nil) else { throw unavailable }
        return value
    }

    public func lock() throws {
        guard preferences == nil else { throw ProxyTransactionError.busy }
        let value = try Self.open()
        guard SCPreferencesLock(value, false) else { throw ProxyTransactionError.busy }
        stagingFailed = false
        preferences = value
    }

    public func unlock() {
        guard let preferences else { return }
        SCPreferencesUnlock(preferences)
        self.preferences = nil
    }

    private static func candidates(_ preferences: SCPreferences) throws -> [(id: String, name: String)] {
        guard let location = SCNetworkSetCopyCurrent(preferences),
              let services = SCNetworkSetCopyServices(location) as? [SCNetworkService] else { throw unavailable }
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
        else { throw Self.unavailable }
        let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
        guard let states = SCDynamicStoreCopyMultiple(store, keys as CFArray, nil) as? [String: [String: Any]]
        else { throw Self.unavailable }
        return keys.compactMap { states[$0]?["PrimaryService"] as? String }
    }

    static func hasConflict(_ state: [String: Any]) -> Bool {
        ["HTTP", "HTTPS", "SOCKS", "FTP", "Gopher", "RTSP", "ProxyAutoConfig", "ProxyAutoDiscovery"]
            .contains { (state[$0 + "Enable"] as? NSNumber)?.boolValue == true }
    }

    public struct Environment: Sendable {
        public let services: Int
        public let selected: Int
        public let conflict: Bool
    }

    /// First-run diagnostics only. No preference lock, writes, or endpoint disclosure.
    public static func inspect(manual: [String]?) throws -> Environment {
        let preferences = try open()
        let candidates = try candidates(preferences)
        let backend = MacProxyBackend()
        let ids = selection(available: Set(candidates.map(\.id)),
                            primary: try backend.primaryServices(), manual: manual)
        guard let state = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { throw unavailable }
        backend.preferences = preferences
        var conflict = hasConflict(state)
        for id in ids {
            guard let snapshot = try backend.read(id) else { throw unavailable }
            if hasConflict(snapshot.configuration ?? [:]) { conflict = true }
        }
        return Environment(services: candidates.count, selected: ids.count, conflict: conflict)
    }

    public func preflight() throws {
        #if DEBUG
        // Also refuse a suspended release transaction while holding the SC lock.
        var info = stat()
        guard lstat("/Library/Wayline/Recovery/recovery.plist", &info) != 0, errno == ENOENT
        else { throw ProxyTransactionError.conflict }
        #endif
        guard let state = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { throw Self.unavailable }
        if Self.hasConflict(state) { throw ProxyTransactionError.conflict }
    }

    public func targets(_ plan: ProxyPlan) throws -> [String] {
        guard let preferences else { throw Self.unavailable }
        let candidates = try Self.candidates(preferences)
        let primary = try primaryServices()
        let ids = Self.selection(available: Set(candidates.map(\.id)), primary: primary, manual: plan.services)
        // A primary outside the selected scope is not a disconnected network.
        guard !ids.isEmpty || primary.isEmpty else { throw Self.unavailable }
        return ids
    }

    // Recovery also needs the old location. Never resolve by display name or
    // BSD interface, which can be reused by an unrelated service.
    private func service(_ id: String) throws -> SCNetworkService? {
        guard let preferences, let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService]
        else { throw Self.unavailable }
        return services.first { SCNetworkServiceGetServiceID($0) as String? == id }
    }

    public func read(_ service: String) throws -> ProxySnapshot? {
        guard let network = try self.service(service) else { return nil }
        guard let protocols = SCNetworkServiceCopyProtocols(network) as? [SCNetworkProtocol]
        else { throw Self.unavailable }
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
            guard existing == nil || SCNetworkServiceRemoveProtocolType(network, type) else { throw Self.unavailable }
            return
        }
        // A failed update after adding the protocol or setting its dictionary
        // must not be committed alongside a successful change on another service.
        guard !stagingFailed else { throw Self.unavailable }
        stagingFailed = true
        guard existing != nil || SCNetworkServiceAddProtocolType(network, type),
              let proxy = SCNetworkServiceCopyProtocol(network, type),
              SCNetworkProtocolSetConfiguration(proxy, snapshot.configuration.map { $0 as CFDictionary }),
              SCNetworkProtocolSetEnabled(proxy, snapshot.enabled) else { throw Self.unavailable }
        stagingFailed = false
    }

    public func commit() throws {
        guard !stagingFailed, let preferences, SCPreferencesCommitChanges(preferences),
              SCPreferencesApplyChanges(preferences) else { throw Self.unavailable }
        SCPreferencesSynchronize(preferences)
    }

    static func matches(_ state: [String: Any], plan: ProxyPlan) -> Bool {
        guard (state["ProxyAutoConfigEnable"] as? NSNumber)?.boolValue != true,
              (state["ProxyAutoDiscoveryEnable"] as? NSNumber)?.boolValue != true,
              ((state["ExcludeSimpleHostnames"] as? NSNumber)?.boolValue ?? false) == plan.simple,
              Set(state["ExceptionsList"] as? [String] ?? []) == Set(plan.exceptions) else { return false }
        for (key, port) in [("HTTP", plan.http), ("HTTPS", plan.https), ("SOCKS", plan.socks)] {
            guard let port else { continue }
            guard (state[key + "Enable"] as? NSNumber)?.boolValue == true,
                  state[key + "Proxy"] as? String == "127.0.0.1",
                  state[key + "Port"] as? Int == port else { return false }
        }
        return true
    }

    static func referencesEndpoint(_ state: [String: Any], plan: ProxyPlan) -> Bool {
        for (key, port) in [("HTTP", plan.http), ("HTTPS", plan.https), ("SOCKS", plan.socks)] {
            if let port, (state[key + "Enable"] as? NSNumber)?.boolValue == true,
               state[key + "Proxy"] as? String == "127.0.0.1", state[key + "Port"] as? Int == port {
                return true
            }
        }
        return false
    }

    public func restored(_ plan: ProxyPlan, services: [String]) throws -> Bool {
        // If the location changed, the new primary may belong to another tool.
        guard !Set(try primaryServices()).isDisjoint(with: services) else { return true }
        return published { !Self.referencesEndpoint($0, plan: plan) }
    }

    public func effective(_ plan: ProxyPlan) throws -> Bool {
        published { Self.matches($0, plan: plan) }
    }

    private func published(_ accepts: ([String: Any]) -> Bool) -> Bool {
        ProxyPublication.wait {
            guard let state = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
            return accepts(state)
        }
    }
}

public extension ProxyBackend {
    func preflight() throws {}

    // Backends without a separate publication layer rely on saved readback.
    func restored(_ plan: ProxyPlan, services: [String]) throws -> Bool { true }
}
