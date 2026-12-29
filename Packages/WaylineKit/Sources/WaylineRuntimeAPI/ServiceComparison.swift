import Foundation
import WaylineDomain

/// A batch shares only immutable definitions. The core constructs a fresh
/// private adapter for each fixed request, including loaded nodes.
public typealias ServiceProbe = @Sendable (ServicePath) async throws -> ServiceComparison

public enum ServicePath: Sendable {
    case fixed(String)
    case current, direct, group(String)
}

public struct ServiceComparison: Sendable {
    public struct Hop: Sendable {
        public let code: Int
        public let identities: [String]
        public let rule: String?

        public init(code: Int, identities: [String], rule: String? = nil) {
            self.code = code
            self.identities = identities
            self.rule = rule
        }
    }

    public enum Issue: Sendable { case busy, localResource, unsupported, invalidPath, interrupted }
    public let result: ServiceResult?
    public let hops: [Hop]
    public let issue: Issue?

    public init(_ result: ServiceResult, hops: [Hop]) {
        self.result = result
        self.hops = hops
        issue = nil
    }

    public init(_ issue: Issue) {
        self.issue = issue
        result = nil
        hops = []
    }
}
