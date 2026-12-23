import Foundation
import WaylineSystemProxy
import WaylineApplication

enum ProxyNetworkServices {
    static func current() throws -> [ProxyNetworkService] {
        try MacProxyBackend.currentServices().map { ProxyNetworkService(id: $0.id, name: $0.name) }
    }
}
