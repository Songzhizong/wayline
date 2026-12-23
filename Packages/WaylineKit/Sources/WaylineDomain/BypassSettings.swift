import Foundation
import WaylineNetworkValues

public struct BypassSettings: Codable, Equatable, Sendable {
    public var bypassLAN = true
    public var excludeSimpleHostnames = true
    public var bypassList = ["localhost", "127.0.0.1", "::1", "*.local"]

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.bypassLAN) {
            bypassLAN = try values.decode(Bool.self, forKey: .bypassLAN)
        }
        if values.contains(.excludeSimpleHostnames) {
            excludeSimpleHostnames = try values.decode(Bool.self, forKey: .excludeSimpleHostnames)
        }
        if values.contains(.bypassList) {
            bypassList = try values.decode([String].self, forKey: .bypassList)
        }
    }

    public typealias InvalidEntry = ProxyExceptions.InvalidEntry

    public static func parse(_ text: String) throws -> [String] {
        try ProxyExceptions.parse(text)
    }
}
