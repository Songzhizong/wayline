import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

extension RuntimeNames {
    // Only public, loaded chains can be requested. Their private paths belong to this compilation.
    func measureChain(_ id: String, address: String,
                      sample: (String) async throws -> ChainMeasurement) async throws -> ChainMeasurement {
        guard forward[id] != nil, let chain = chains[id], let first = chain.paths.first else {
            throw RuntimeFailure.unavailable
        }
        guard ServiceTarget("测速", address).valid else { throw RuntimeFailure.invalid }
        if chain.mode == .fixed { return try await sample(first.name) }

        var responses = [String: Int]()
        var summary: ChainMeasurement?
        var timeout = false
        for path in chain.paths {
            try Task.checkCancellation()
            let result = try await sample(path.name)
            timeout = timeout || result.timedOut
            guard let ms = result.responseMS else { continue }
            responses[path.relay] = ms
            if summary == nil || (chain.mode == .automatic && ms < (summary?.responseMS ?? .max)) {
                summary = result
            }
        }
        return ChainMeasurement(relayMS: summary?.relayMS, exitMS: summary?.exitMS,
            responseMS: summary?.responseMS, timedOut: summary == nil && timeout, responses: responses)
    }
}
