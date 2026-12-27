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
}
