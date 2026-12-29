import Foundation
import WaylineDomain

@MainActor
public final class SettingsDrafts {
    public enum Page: String, CaseIterable, Sendable {
        case proxy = "本地代理", capture = "网络接管", core = "内核设置", testing = "测速与检测"
    }

    public struct Failure: Error {
        public let page: Page
        public let field: SettingID?
        public let message: String
        public let kernelSection: KernelSettings.Issue.Section?
        public internal(set) var conflictingFile: URL?
    }

    public let proxy: ProxyEditor
    public let capture: CaptureEditor
    public let kernel: KernelEditor
    let store: SettingsStore

    public init(store: SettingsStore, services: @escaping @Sendable () throws -> [ProxyNetworkService],
                interfaces: @escaping @Sendable () throws -> [String]) {
        self.store = store
        proxy = ProxyEditor(store: store)
        capture = CaptureEditor(store: store, discover: services)
        kernel = KernelEditor(store: store, discover: interfaces)
    }

    public var changed: [Page] {
        Page.allCases.filter { hasChanges(on: $0) }
    }

    private func hasChanges(on page: Page) -> Bool {
        switch page {
        case .proxy: proxy.changed
        case .capture: capture.changed
        case .core: kernel.coreChanged
        case .testing: kernel.draft.speedTest != store.settings.kernel.speedTest
        }
    }

    public func discard() {
        proxy.load(store.settings.proxy)
        capture.discard()
        kernel.load(store.settings.kernel)
    }

    public func failure(for page: Page) -> Failure? {
        guard hasChanges(on: page) else { return nil }
        do { _ = try validated(pages: [page]); return nil }
        catch { return error }
    }

    public func validated() throws(Failure) -> AppSettings {
        try validated(pages: changed)
    }

    // Single-page edits use saved dependencies. Combined edits apply the proxy draft first.
    private func validated(pages: [Page]) throws(Failure) -> AppSettings {
        var value = store.settings
        for page in pages {
            do {
                switch page {
                case .proxy: value.proxy = try proxy.candidate(forSave: true)
                case .capture: value = try capture.validated(over: value)
                case .core:
                    value.kernel = try kernel.coreDraft().validated(force: kernel.force, skip: kernel.skip,
                                                                    preserving: store.settings.kernel)
                    value.kernel.speedTest = store.settings.kernel.speedTest
                case .testing:
                    var candidate = KernelSettings()
                    candidate.speedTest = kernel.draft.speedTest
                    value.kernel.speedTest = try candidate.validated(force: "", skip: "", preserving: store.settings.kernel).speedTest
                }
            } catch {
                let field: SettingID?
                switch error {
                case let issue as ParameterIssue: field = issue.id
                case let issue as TUNSettings.Issue: field = issue.field
                case let issue as KernelSettings.Issue: field = issue.field
                case is BypassSettings.InvalidEntry: field = .bypass
                case is ProxyError: field = proxy.invalidPort(forSave: true)
                default: field = nil
                }
                throw Failure(page: page, field: field, message: error.localizedDescription,
                              kernelSection: (error as? KernelSettings.Issue)?.section)
            }
        }
        if pages.contains(.proxy), let issue = store.listenerIssue(for: value) {
            throw Failure(page: .proxy, field: issue.id, message: issue.message, kernelSection: nil)
        }
        return value
    }

    public func save(_ page: Page) throws(Failure) {
        guard hasChanges(on: page) else { return }
        try save(pages: [page])
    }

    public func saveAll() throws(Failure) {
        try save(pages: changed)
    }

    private func save(pages: [Page]) throws(Failure) {
        guard let first = pages.first else { return }
        var value: AppSettings
        do { value = try validated(pages: pages) }
        catch { store.logEvent?(.settingsRejected); throw error }
        let login = pages.contains(.proxy) ? proxy.newLogin : nil
        if login != nil { value.proxy.credentialID = UUID() }
        do {
            try store.write(value, login: login)
        } catch {
            let page = error.field.flatMap { SettingItem[$0].category.draftPage } ?? first
            throw Failure(page: page, field: error.field, message: error.message, kernelSection: nil,
                          conflictingFile: error.conflictingFile)
        }
        for page in pages {
            switch page {
            case .proxy: proxy.load(store.settings.proxy)
            case .capture: capture.discard()
            case .core: kernel.loadCore(store.settings.kernel)
            case .testing: kernel.draft.speedTest = store.settings.kernel.speedTest
            }
        }
    }
}
