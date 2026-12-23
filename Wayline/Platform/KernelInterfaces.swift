import Foundation
import SystemConfiguration

enum KernelInterfaces {
    static func names() throws -> [String] {
        guard let items = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { throw CocoaError(.fileReadUnknown) }
        let names = items.compactMap { SCNetworkInterfaceGetBSDName($0) as String? }
        return Set(names).sorted()
    }
}
