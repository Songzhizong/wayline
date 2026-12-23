import WaylineDomain

public protocol PortAvailabilityChecking: Sendable {
    func checkTCP(port: Int, allowLan: Bool) -> PortAvailability
}

/// Serialize temporary binds so simultaneous UI and startup checks never conflict with one another.
public actor PortInspector {
    private let checker: any PortAvailabilityChecking

    public init(_ checker: any PortAvailabilityChecking) { self.checker = checker }

    public func inspect(_ listeners: ListenerPorts, suggest: Bool = false) -> PortReport {
        var results = [ListenerPorts.Kind: PortAvailability]()
        var suggestions = [ListenerPorts.Kind: Int]()
        var reserved = Set(listeners.ports.values.map(\.port))
        for kind in listeners.enabled {
            guard !Task.isCancelled, let number = listeners.ports[kind]?.port else { break }
            let status = checker.checkTCP(port: number, allowLan: listeners.allowLan)
            results[kind] = status
            guard suggest, status == .occupied || status == .denied else { continue }
            let direction = number <= 65515 ? 1 : -1
            for offset in 1...20 {
                if Task.isCancelled { break }
                let candidate = number + direction * offset
                guard reserved.insert(candidate).inserted else { continue }
                if checker.checkTCP(port: candidate, allowLan: listeners.allowLan) == .available {
                    suggestions[kind] = candidate
                    break
                }
            }
        }
        return PortReport(listeners: listeners, results: results, suggestions: suggestions)
    }
}

/// Keep only the saved configuration and the most recent distinct draft.
/// Order by request, not wall clock or the order in which tasks resume.
struct PortResults {
    private struct Entry {
        let request: UInt64
        let report: PortReport
    }
    private var entries = [Entry]()

    func latest(for plan: ListenerPorts) -> PortReport? {
        entries.first { $0.report.listeners == plan }?.report
    }

    mutating func publish(_ report: PortReport, request: UInt64, saved: ListenerPorts) {
        let plan = report.listeners
        guard !plan.enabled.isEmpty, plan.enabled.allSatisfy({ report.results[$0] != nil }) else { return }
        // Saving can turn the last draft into the saved plan between requests.
        let candidates = entries + [Entry(request: request, report: report)]
        let current = candidates.filter { $0.report.listeners == saved }.max { $0.request < $1.request }
        let draft = candidates.filter { $0.report.listeners != saved }.max { $0.request < $1.request }
        entries = [current, draft].compactMap { $0 }
    }
}
