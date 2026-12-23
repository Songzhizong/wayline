import WaylineApplication
import WaylineDomain

public struct MockPortChecker: PortAvailabilityChecking {
    private let statuses: [Int: PortAvailability]
    public init(_ statuses: [Int: PortAvailability] = [:]) { self.statuses = statuses }
    public func checkTCP(port: Int, allowLan: Bool) -> PortAvailability { statuses[port] ?? .available }
}
