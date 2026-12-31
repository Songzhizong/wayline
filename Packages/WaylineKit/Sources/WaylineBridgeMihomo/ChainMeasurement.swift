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

    private var groups = [String: (yaml: String, members: [String])]()

    init(_ output: MihomoCompilation, includeGroups: Bool = false) throws {
        names = output.names
        let root = try YAML.parse(String(decoding: output.yaml, as: UTF8.self))
        for node in root["proxies"]?.sequence ?? [] {
            try Task.checkCancellation()
            guard let name = node["name"]?.string else { throw RuntimeFailure.invalid }
            let row = try Yams.serialize(node: YAML.list([node]), width: -1, allowUnicode: true)
            rows[name] = (row, node["dialer-proxy"]?.string)
        }
        guard includeGroups else { return }
        for group in root["proxy-groups"]?.sequence ?? [] {
            try Task.checkCancellation()
            guard let name = group["name"]?.string, let members = group["proxies"]?.sequence,
                  group["use"] == nil else { continue }
            let row = try Yams.serialize(node: YAML.list([group]), width: -1, allowUnicode: true)
            groups[name] = (row, members.compactMap { $0.string })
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

    // Postorder lets Mihomo resolve every member inside this request. The last row is the root.
    func dnsPath(_ id: String) throws -> String? {
        if let row = independent(id) { return row }
        guard let name = names.forward[id] else { return nil }
        var emitted: Set<String> = ["DIRECT", "REJECT"]
        var yaml = ""
        func append(_ key: String) throws {
            try Task.checkCancellation()
            guard emitted.insert(key).inserted else { return }
            if let row = rows[key] {
                if let via = row.via { try append(via) }
                yaml += row.yaml
            } else if let group = groups[key] {
                for member in group.members { try append(member) }
                yaml += group.yaml
            } else { throw RuntimeFailure.unavailable }
        }
        try append(name)
        return yaml.isEmpty ? nil : yaml
    }
}
