import Foundation
import Network
import Security
import WaylineDomain

public struct ServerProbe: Equatable, Sendable {
    public enum State: String, Sendable {
        case reachable = "可达", quic = "QUIC 可达", port = "端口可达", refused = "连接拒绝", timedOut = "连接超时"
        case dns = "解析失败", failed = "连接失败", unsupported = "无法单测", negotiation = "协商失败"
        case unconfirmed = "未确认", notRun = "未执行"
        public var positive: Bool { self == .reachable || self == .port || self == .quic }
    }
    public let state: State
    public let ip: String?
    public init(_ state: State, ip: String? = nil) { self.state = state; self.ip = ip }

    public typealias Run = @Sendable (ServerEndpoint, Int) async -> Self

    // Use the configured transport. A connected UDP socket alone says nothing about the peer.
    public static func connect(_ endpoint: ServerEndpoint, timeout: Int) async -> Self {
        guard let port = endpoint.port, port > 0, let number = NWEndpoint.Port(rawValue: port)
        else { return Self(.unsupported) }
        let parameters: NWParameters
        if endpoint.tcp { parameters = .tcp }
        else if let alpn = endpoint.quicALPN, alpn.allSatisfy({ (1...255).contains($0.utf8.count) }) {
            let options = NWProtocolQUIC.Options(alpn: alpn)
            if let sni = endpoint.serverName { sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, sni) }
            parameters = NWParameters(quic: options)
        } else { return Self(.unsupported) }
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: number, using: parameters)
        let (stream, sink) = AsyncStream<Self>.makeStream()
        defer { sink.finish(); connection.stateUpdateHandler = nil; connection.cancel() }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let address: String?
                switch connection.currentPath?.remoteEndpoint {
                case .hostPort(.ipv4(let ip), _): address = ip.debugDescription
                case .hostPort(.ipv6(let ip), _): address = String(ip.debugDescription.prefix { $0 != "%" })
                default: address = nil
                }
                guard endpoint.socksGreeting else {
                    sink.yield(Self(endpoint.tcp ? .port : .quic, ip: address))
                    return
                }
                // Negotiate only the method. Never send credentials or a destination here.
                connection.send(content: Data([5, 2, 0, 2]), completion: .contentProcessed { error in
                    guard error == nil else { sink.yield(Self(.negotiation, ip: address)); return }
                    connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, _ in
                        let accepted = data == Data([5, 0]) || data == Data([5, 2])
                        sink.yield(Self(accepted ? .reachable : .negotiation, ip: address))
                    }
                })
            case .failed(let error), .waiting(let error):
                switch error {
                case .posix(.ECONNREFUSED): sink.yield(Self(.refused))
                case .posix(.ETIMEDOUT): sink.yield(Self(.timedOut))
                case .dns: sink.yield(Self(.dns))
                default: sink.yield(Self(.failed))
                }
            case .cancelled: sink.finish()
            default: break
            }
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            sink.yield(Self(.timedOut))
        }
        defer { timer.cancel() }
        connection.start(queue: .global(qos: .utility))
        for await result in stream { return result }
        return Self(.failed)
    }
}
