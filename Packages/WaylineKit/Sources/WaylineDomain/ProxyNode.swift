public struct ProxyNode: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let name: String
    public let region: String
    public let source: String
    public let transport: String

    public init(id: String, name: String, region: String, source: String, transport: String) {
        self.id = id
        self.name = name
        self.region = region
        self.source = source
        self.transport = transport
    }
}
