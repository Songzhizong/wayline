import Foundation
import Yams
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

/// Serialize each compiled definition once. A request takes only its own
/// outbound and dialers, including private paths of multi-relay chains.
struct MeasurementAdapters: Sendable {
    let names: RuntimeNames
    private var rows = [String: (yaml: String, via: String?)]()

    init(_ output: MihomoCompilation) throws {
        names = output.names
        let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
        for node in root["proxies"]?.sequence ?? [] {
            try Task.checkCancellation()
            guard let name = node["name"]?.string else { throw RuntimeFailure.invalid }
            let row = try Yams.serialize(node: YAML.list([node]), width: -1, allowUnicode: true)
            rows[name] = (row, node["dialer-proxy"]?.string)
        }
    }

    func path(_ name: String) throws -> String {
        var next: String? = name
        var yaml = ""
        var visited = Set<String>()
        while let key = next, key != "DIRECT" {
            try Task.checkCancellation()
            guard visited.insert(key).inserted, let row = rows[key] else { throw RuntimeFailure.unavailable }
            yaml += row.yaml
            next = row.via
        }
        return yaml
    }

    func independent(_ id: String) -> String? {
        guard let name = names.forward[id], let row = rows[name], row.via == nil else { return nil }
        return row.yaml
    }
}
