import Foundation
import Observation
import WaylineDomain
import WaylineApplication
import WaylinePersistence
import WaylineBridgeMihomo

@MainActor @Observable
final class ServiceLibraryModel {
    private let bridge: MihomoBridge
    private let updates: ServiceUpdates
    private weak var model: OverviewModel?
    private(set) var checking = false
    private(set) var checked: Date?
    private(set) var pending = false
    private(set) var message: String?
    @ObservationIgnored private var monitor: Task<Void, Never>?

    init(files: PersonalFiles, bridge: MihomoBridge, model: OverviewModel) {
        self.bridge = bridge
        let store = ServiceUpdates(files: files)
        self.updates = store
        self.model = model
        monitor = Task(priority: .utility) { [weak self, weak model] in
            let status = await Task.detached { (store.lastCheck, Result { try store.pending() != nil }) }.value
            if self?.checking == false, self?.checked == nil {
                self?.checked = status.0
                do { self?.pending = try status.1.get() }
                catch { self?.message = self?.failure(error) }
            }
            guard store.configured else { return }
            var retry = Date.distantPast
            while !Task.isCancelled {
                if let model, model.settings.loadError == nil, model.personal.document != nil,
                   model.settings.settings.kernel.automaticServices != false, Date() >= retry,
                   Date().timeIntervalSince(self?.checked ?? .distantPast) >=
                    Double(model.settings.settings.kernel.serviceIntervalDays?.rawValue ?? 7) * 86400 {
                    await self?.check(manual: false)
                    retry = Date().addingTimeInterval(3600)
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    deinit { monitor?.cancel() }

    func check(manual: Bool) async {
        guard !checking, let model else { return }
        checking = true
        message = nil
        defer { checking = false }
        do {
            pending = try await updates.check()
            checked = updates.lastCheck
            if pending {
                if model.power.phase == .stopped || model.power.phase == .failed {
                    try await activate(starting: false)
                }
            } else if manual { message = String(localized: "已是最新版本。", table: "Settings") }
        } catch {
            if manual || pending { message = failure(error) }
        }
    }

    private func failure(_ error: Error) -> String {
        switch error {
        case ServiceUpdates.Failure.noKey: String(localized: "尚未配置服务库签名公钥。", table: "Rules")
        case ServiceUpdates.Failure.signature: String(localized: "服务库签名无效。", table: "Rules")
        case ServiceUpdates.Failure.format: String(localized: "服务库格式不兼容或地址无效。", table: "Rules")
        case ServiceUpdates.Failure.integrity: String(localized: "服务库长度或摘要不匹配。", table: "Rules")
        case ServiceUpdates.Failure.obsolete: String(localized: "已拒绝过期的服务库版本。", table: "Rules")
        case is URLError, ServiceUpdates.Failure.transfer: String(localized: "服务库下载失败，请检查网络后重试。", table: "Rules")
        default: String(localized: "服务库未能应用，保留当前版本。请检查配置后重试。", table: "Rules")
        }
    }

    func restored() {
        pending = false
        message = nil
    }

    func beforeStart() async {
        do { try await activate(starting: true) }
        catch { message = failure(error) }
    }

    private func activate(starting: Bool) async throws {
        guard let model, let sources = model.personal.sources else { return }
        let updates = updates
        guard let candidate = try await Task.detached(operation: { try updates.pending() }).value else {
            pending = false
            return
        }
        pending = true
        let stamp = model.generation
        let library = model.personal.value.binding(candidate.services)
        guard let local = model.local else { throw SourceIssue.stale }
        try await local.preflight(library, generation: stamp, using: bridge)
        try Task.checkCancellation()
        guard model.isCurrent(stamp, store: sources), model.local?.status == nil,
              starting || model.power.phase == .stopped || model.power.phase == .failed else { throw SourceIssue.stale }
        try model.personal.activate(candidate, from: updates)
        model.refreshServicePlan(sources)
        pending = false
        message = String(localized: "服务库已更新。", table: "Rules")
    }
}
