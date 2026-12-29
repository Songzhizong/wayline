import Foundation
import Observation
import WaylineDomain

@Observable @MainActor
public final class KernelEditor {
    public let store: SettingsStore
    public var draft: KernelSettings
    public var force: String
    public var skip: String
    public private(set) var interfaces: [String] = []
    private let discover: @Sendable () throws -> [String]

    public init(store: SettingsStore, discover: @escaping @Sendable () throws -> [String]) {
        self.store = store
        self.discover = discover
        let saved = store.settings.kernel
        draft = saved
        force = saved.sniffer.forceDomains.joined(separator: "\n")
        skip = saved.sniffer.skipDomains.joined(separator: "\n")
    }

    public private(set) var interfaceNames: Set<String>?
    @ObservationIgnored private var generation = 0

    public func refresh() {
        generation += 1
        apply(try? discover())
    }

    public func refreshInBackground() async {
        generation += 1
        let request = generation
        let items = await Task.detached(priority: .utility) { [discover] in try? discover() }.value
        guard request == generation, !Task.isCancelled else { return }
        apply(items)
    }

    private func apply(_ items: [String]?) {
        if interfaces != items ?? [] { interfaces = items ?? [] }
        let ids = items.map { Set($0) }
        if interfaceNames != ids { interfaceNames = ids }
    }

    public func repairValue(for timing: KernelSettings.Timing) -> Int? {
        guard !timing.bounds.contains(draft[keyPath: timing.key]) else { return nil }
        let saved = store.settings.kernel[keyPath: timing.key]
        return timing.bounds.contains(saved) ? saved : KernelSettings()[keyPath: timing.key]
    }

    public func shows(_ timing: KernelSettings.Timing, editing: Bool = false) -> Bool {
        editing || timing.enabled(in: draft) || repairValue(for: timing) != nil
    }

    public func repair(_ timing: KernelSettings.Timing) {
        guard let value = repairValue(for: timing) else { return }
        draft[keyPath: timing.key] = value
    }

    public var changed: Bool { differs(from: store.settings.kernel) }
    public var isDefault: Bool { !differs(from: KernelSettings()) }

    public var coreChanged: Bool { differs(from: store.settings.kernel, ignoringSpeed: true) }
    public var coreIsDefault: Bool { !differs(from: KernelSettings(), ignoringSpeed: true) }

    private func differs(from saved: KernelSettings, ignoringSpeed: Bool = false) -> Bool {
        // Compare text-backed fields by their raw input, not the last loaded values.
        var parameters = draft
        if ignoringSpeed { parameters.speedTest = saved.speedTest }
        parameters.sniffer.forceDomains = saved.sniffer.forceDomains
        parameters.sniffer.skipDomains = saved.sniffer.skipDomains
        return parameters != saved || force != saved.sniffer.forceDomains.joined(separator: "\n")
            || skip != saved.sniffer.skipDomains.joined(separator: "\n")
    }

    public func loadCore(_ value: KernelSettings) {
        var core = value
        core.speedTest = draft.speedTest
        load(core)
    }

    public func load(_ value: KernelSettings) {
        draft = value
        force = value.sniffer.forceDomains.joined(separator: "\n")
        skip = value.sniffer.skipDomains.joined(separator: "\n")
    }

    func coreDraft() -> KernelSettings {
        var value = draft
        value.speedTest = store.settings.kernel.speedTest
        return value
    }

    func validated(forSave: Bool = false) throws -> KernelSettings {
        try draft.validated(force: force, skip: skip, preserving: forSave ? store.settings.kernel : nil)
    }

    public var issue: String? {
        do { _ = try validated() }
        catch { return error.localizedDescription }
        return nil
    }

    public var saveIssue: String? {
        do { _ = try validated(forSave: true) }
        catch { return error.localizedDescription }
        return nil
    }

    public func save() {
        guard let value = try? validated(forSave: true) else { return }
        store.update { $0.kernel = value }
        if store.settings.kernel == value { load(value) }
    }
}
