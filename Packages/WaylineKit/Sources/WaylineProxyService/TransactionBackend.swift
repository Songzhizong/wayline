import Foundation

/// A lock covers selection, comparison and staging. Unlocking discards uncommitted changes.
public protocol ProxyBackend: AnyObject {
    func lock() throws
    func unlock()
    func preflight() throws -> [String: Any]
    func targets(_ plan: ProxyPlan) throws -> [String]
    func read(_ service: String) throws -> ProxySnapshot?
    func write(_ snapshot: ProxySnapshot, service: String) throws
    func commit() throws
    func effective(_ plan: ProxyPlan) throws -> Bool
    func restored(_ plan: ProxyPlan, services: [String]) throws -> Bool
}

public struct ProxySnapshot {
    static let proxyKeys = ["HTTP", "HTTPS", "SOCKS", "FTP", "Gopher", "RTSP", "ProxyAutoConfig", "ProxyAutoDiscovery"]

    static func hasConflict(_ state: [String: Any]) -> Bool {
        proxyKeys.contains { (state[$0 + "Enable"] as? NSNumber)?.boolValue == true }
    }

    public var present: Bool
    public var enabled: Bool
    public var configuration: [String: Any]?

    public init(present: Bool, enabled: Bool, configuration: [String: Any]?) {
        self.present = present
        self.enabled = enabled
        self.configuration = configuration
    }
}

public enum ProxyTransactionError: Error {
    case conflict, busy, journal, unavailable, changed, bypassChanged, targetsChanged, offline, recovery
}
