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
        var failure: ChainMeasurement?
        for path in chain.paths {
            try Task.checkCancellation()
            let result = try await sample(path.name)
            guard let ms = result.responseMS else {
                // If every path fails, keep the stages from one matching failure.
                // Preserve the usual timeout precedence without mixing different paths.
                if failure == nil || (result.timedOut && failure?.timedOut == false) ||
                    (failure?.timedOut == result.timedOut && failure?.relayMS == nil && result.relayMS != nil) {
                    failure = result
                }
                continue
            }
            responses[path.relay] = ms
            if summary == nil || (chain.mode == .automatic && ms < (summary?.responseMS ?? .max)) {
                summary = result
            }
        }
        if summary == nil, let failure { return failure }
        return ChainMeasurement(relayMS: summary?.relayMS, exitMS: summary?.exitMS,
            responseMS: summary?.responseMS, responses: responses)
    }
}
