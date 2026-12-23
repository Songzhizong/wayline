import WaylineApplication
import WaylineDomain
import Foundation
import Combine
import Observation

@MainActor @Observable
final class MenuBarStatus {
    private let model: OverviewModel
    private var settings: SettingsStore { model.settings }
    @ObservationIgnored private var timer: AnyCancellable?
    private(set) var sample: (down: Double, up: Double)?
    var appearance: AppSettings.Appearance {
        get { settings.settings.appearance }
        set {
            let old = appearance
            settings.update { $0.appearance = newValue }
            if old.showsRates != appearance.showsRates || old.refreshSeconds != appearance.refreshSeconds {
                updateTimer()
            }
        }
    }
    var showsRates: Bool {
        get { settings.settings.appearance.showsRates }
        set { appearance.showsRates = newValue }
    }

    init(model: OverviewModel) {
        self.model = model
        observePower()
    }

    private func observePower() {
        withObservationTracking {
            _ = model.power.started
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePower() }
        }
        updateTimer()
    }

    // Owned by the session so closing the window doesn't freeze the menu bar.
    func updateTimer() {
        timer = nil
        sample = nil
        guard showsRates, model.started != nil else { return }
        refresh(at: .now)

        // Changing the status item width while AppKit tracks a menu can dismiss
        // its submenu. Default-mode ticks resume when menu tracking ends.
        timer = Timer.publish(every: TimeInterval(appearance.refreshSeconds), on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] date in self?.refresh(at: date) }
    }

    // Only publish on timer ticks. Observing the live history from RouteIcon
    // would also redraw for every controller response.
    private func refresh(at date: Date) {
        guard let start = model.started else { sample = nil; return }
        let tick = max(0, Int(date.timeIntervalSince(start)))
        sample = model.local?.latestRate(at: tick) ?? model.traffic(tick)
    }
}
