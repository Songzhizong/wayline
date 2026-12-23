import Foundation
import Observation
import WaylineDomain

public protocol LANAddressProviding: Sendable {
    func addresses() async throws -> [LANAddress]
    func changes() -> AsyncStream<Void>
}

@Observable @MainActor
public final class LANNetworks {
    public enum Status { case loading, ready, failed }
    public enum Change { case address, network }
    public private(set) var status = Status.loading
    public private(set) var addresses: [LANAddress] = []
    public private(set) var selected: LANAddress?
    public private(set) var change: Change?
    private var preferred: LANAddress?
    private var revision = 0
    private let provider: any LANAddressProviding

    public init(provider: any LANAddressProviding) { self.provider = provider }

    public func select(_ item: LANAddress) {
        guard addresses.contains(item) else { return }
        selected = item
        preferred = item
        change = nil
    }

    public func clearChange() { change = nil }

    public func observe() async {
        let events = provider.changes()
        await refresh()
        for await _ in events {
            guard !Task.isCancelled else { return }
            await refresh()
        }
    }

    public func refresh() async {
        revision += 1
        let ticket = revision
        if addresses.isEmpty { status = .loading }
        do {
            let values = try await provider.addresses()
            guard !Task.isCancelled, ticket == revision else { return }
            var seen = Set<String>()
            let available = values.sorted { a, b in
                if a.primary != b.primary { return a.primary }
                if a.interface != b.interface { return a.interface < b.interface }
                return a.ip < b.ip
            }.filter { seen.insert($0.id).inserted }
            let previous = selected
            if let preferred {
                let match = available.first { $0.id == preferred.id }
                    ?? available.first { $0.interface == preferred.interface }
                self.preferred = match
            }
            addresses = available
            selected = preferred ?? available.first
            status = .ready
            if let previous, let selected, previous.id != selected.id {
                change = previous.interface == selected.interface ? .address : .network
            } else if selected == nil { change = nil }
        } catch {
            guard !Task.isCancelled, ticket == revision else { return }
            addresses = []
            selected = nil
            change = nil
            status = .failed
        }
    }
}
