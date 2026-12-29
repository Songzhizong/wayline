import Foundation
import WaylineApplication
import WaylineDomain
import WaylineRuntimeAPI

extension MihomoBridge {
    public func prepareComparison(_ target: ServiceTarget, input: RuntimeConfiguration?, in live: Active) async throws -> ServiceProbe {
        guard ServiceSelection.host(target) != nil, target.outlet.isEmpty else { throw RuntimeFailure.invalid }
        let adapters = try input.map { try MeasurementAdapters(Self.measurementPlan($0)) }
        return { path in
            try await Self.compare(target, via: path, adapters: adapters, in: live)
        }
    }

    private static func compare(_ target: ServiceTarget, via path: ServicePath, adapters: MeasurementAdapters?,
                                in live: Active) async throws -> ServiceComparison {
        var names = live.candidate.output.names
        let proxy: String
        var definitions: String?
        switch path {
        case .current: proxy = ""
        case .direct: proxy = "DIRECT"
        case .group(let id):
            guard id.hasPrefix("group:"), live.candidate.labels[id] != nil,
                  let name = names.forward[id] else { return .init(.unsupported) }
            proxy = name
        case .fixed(let id):
            guard let adapters, let name = adapters.names.forward[id], name.hasPrefix("wl_") else { return .init(.invalidPath) }
            names = adapters.names
            proxy = name
            do { definitions = try adapters.path(name) }
            catch {
                try Task.checkCancellation()
                return .init(.invalidPath)
            }
        }
        let reference = definitions == nil
        let check = MihomoController.Check(address: target.address, method: target.method, proxy: proxy, timeout: target.timeout,
                                           generation: live.generation, follow: target.follow, reference: reference, adapters: definitions)
        try Task.checkCancellation()
        let report: MihomoController.Report
        do { report = try await live.controller.compare(check) }
        catch ControllerError.descriptorLimit { return .init(.localResource) }
        catch ControllerError.rejected(503) { return .init(.busy) }
        catch ControllerError.rejected(403) { return .init(.unsupported) }
        catch ControllerError.rejected(400) { return .init(.invalidPath) }
        catch {
            try Task.checkCancellation()
            return .init(.interrupted)
        }
        let hops = (report.hops ?? []).map { item in
            let chain = item.chain ?? []
            let ids = chain.compactMap { names.reverse[$0]?.first }
            return ServiceComparison.Hop(code: item.code, identities: ids.count == chain.count ? ids : [],
                rule: reference ? Self.checkedRule(item.rule, item.payload, item.chain, live) : nil)
        }
        let outlet: Connection.Exit = reference ? live.candidate.connectionExit([report.exit], known: true) : .unknown
        return ServiceComparison(Self.serviceResult(report, target: target, outlet: outlet,
            rule: reference ? Self.checkedRule(report.rule, report.payload, report.chain, live) : nil), hops: hops)
    }
}
