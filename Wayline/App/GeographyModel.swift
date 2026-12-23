import Foundation
import Observation
import WaylineApplication
import WaylinePersistence

@MainActor @Observable
final class GeographyModel {
    private let database: CountryDatabase
    private(set) var status: CountryDatabase.Status?
    private(set) var loaded = false
    private(set) var message: String?
    private(set) var updating = false
    @ObservationIgnored private var monitor: Task<Void, Never>?

    init(_ database: CountryDatabase) {
        self.database = database
    }

    func refresh() async {
        status = await database.status()
        loaded = true
    }

    func observe(_ settings: SettingsStore) {
        monitor?.cancel()
        monitor = Task(priority: .utility) { [weak self, weak settings, database] in
            while !Task.isCancelled {
                guard let settings else { return }
                let geo = settings.settings.kernel.geo
                if settings.loadError == nil, geo.autoUpdate,
                   await database.isDue(after: geo.intervalHours),
                   !Task.isCancelled, settings.settings.kernel.geo == geo {
                    await self?.update(after: geo.intervalHours)
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func update(after hours: Int? = nil) async {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        message = nil
        do {
            let result = try await database.update(ifDueAfter: hours)
            await refresh()
            switch result {
            case .skipped: break
            case .updated where status?.source == .cached:
                message = String(localized: "新版本已验证，下次启动本地代理时生效。", table: "Settings")
            default:
                if hours == nil { message = String(localized: "已是最新版本。", table: "Settings") }
            }
        } catch {
            await refresh()
            guard !Task.isCancelled else { return }
            if status == nil {
                message = String(localized: "没有可用的数据库，请联网后重试。", table: "Settings")
            } else if hours == nil {
                message = String(localized: "更新未完成，仍可使用当前版本。", table: "Settings")
            }
        }
    }

    deinit { monitor?.cancel() }
}
