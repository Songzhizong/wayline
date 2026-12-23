import Foundation

public struct LANAddress: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable { case wifi, ethernet, cellular }
    public let interface: String
    public let name: String
    public let kind: Kind
    public let ip: String
    public let primary: Bool

    public var id: String { interface + "/" + ip }
    public var label: String { name + " · " + interface }

    public init?(interface: String, name: String, kind: Kind, ip: String, primary: Bool = false) {
        let bytes = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == ip,
              (1...223).contains(bytes[0]), bytes[0] != 127,
              !(bytes[0] == 169 && bytes[1] == 254) else { return nil }
        self.interface = interface
        self.name = name
        self.kind = kind
        self.ip = ip
        self.primary = primary
    }
}

extension ProxySettings {
    public enum Service: String, CaseIterable, Sendable { case http = "HTTP", socks = "SOCKS5" }

    public func listener(for service: Service) -> (kind: ListenerPorts.Kind, port: Int)? {
        let dedicated = service == .http ? httpPort : socksPort
        if dedicated.enabled { return (service == .http ? .http : .socks, dedicated.port) }
        return mixedPort.enabled ? (.mixed, mixedPort.port) : nil
    }

    public func lanAddress(for service: Service, on network: LANAddress) -> String? {
        guard allowLan, let listener = listener(for: service) else { return nil }
        return "\(network.ip):\(listener.port)"
    }
}
