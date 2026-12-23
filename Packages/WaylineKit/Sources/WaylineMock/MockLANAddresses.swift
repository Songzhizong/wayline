import WaylineApplication
import WaylineDomain

public struct MockLANAddresses: LANAddressProviding {
    public enum Sample: Sendable { case single, multiple, offline, failed }
    private enum Failure: Error { case unavailable }
    private let sample: Sample
    public init(_ sample: Sample = .multiple) { self.sample = sample }

    public func addresses() async throws -> [LANAddress] {
        let wifi = LANAddress(interface: "en0", name: "Wi-Fi", kind: .wifi, ip: "192.168.1.100", primary: true)
        let wired = LANAddress(interface: "en5", name: "以太网", kind: .ethernet, ip: "192.168.2.101")
        switch sample {
        case .single: return [wifi].compactMap { $0 }
        case .multiple: return [wifi, wired].compactMap { $0 }
        case .offline: return []
        case .failed: throw Failure.unavailable
        }
    }

    public func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}
