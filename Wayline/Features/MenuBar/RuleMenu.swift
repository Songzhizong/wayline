import AppKit
import Observation
import WaylineDomain

@MainActor
final class RuleMenu {
    private let model: OverviewModel
    private let panel: MacPanel
    private let menu: NSMenu
    private let master: NSMenuItem
    private var rows: [(id: UUID, item: NSMenuItem)] = []

    init(parent: NSMenu, model: OverviewModel, panel: MacPanel) {
        self.model = model
        self.panel = panel
        let personal = model.personal
        menu = parent.branch(String(localized: "个人规则"), value: model.ruleStatus)
        master = menu.command(String(localized: "启用个人规则")) {
            personal.toggleRules()
            if personal.confirmPause { panel.presentFromMenu(.rules) }
        }
        menu.divide()
        for rule in personal.value.rules {
            let toggle: @MainActor () -> Void = { [weak self, id = rule.id] in self?.toggle(id) }
            let item = menu.command(rule.name, perform: toggle)
            item.view = MenuCommandView(rule.name, style: .rule, action: toggle)
            rows.append((rule.id, item))
        }
        if !rows.isEmpty { menu.divide() }
        menu.command(String(localized: "管理个人规则…", table: "MenuBar"), enabled: panel.canNavigateFromMenu) {
            panel.presentFromMenu(.rules)
        }
        observe()
    }

    private func canToggle(_ rule: PersonalRule, outlet: RuleOutlet) -> Bool {
        let personal = model.personal
        return panel.canNavigateFromMenu && !personal.paused && !personal.busy && personal.failure == nil
            && personal.document != nil && (rule.enabled || (!outlet.invalid && !outlet.checking))
    }

    // Keep the open submenu and its keyboard selection intact while a save completes.
    private func observe() {
        withObservationTracking {
            let personal = model.personal
            if let parent = menu.supermenu?.items.first(where: { $0.submenu === menu }) {
                parent.columns(menu.title, model.ruleStatus)
                parent.view?.needsDisplay = true
            }
            master.state = !personal.paused && personal.failure == nil ? .on : .off
            master.isEnabled = panel.canNavigateFromMenu && personal.failure == nil && !personal.busy
            let rules = personal.value.rules
            guard rows.elementsEqual(rules, by: { $0.id == $1.id }) else {
                menu.cancelTracking()
                return
            }
            for (row, rule) in zip(rows, rules) {
                let outlet = model.outlet(rule.exit)
                let detail = outlet.checking ? String(localized: "检查出口中", table: "Rules")
                    : outlet.invalid ? String(localized: "出口待修复", table: "Rules") : outlet.title
                if row.item.title != rule.name { row.item.title = rule.name }
                row.item.state = rule.enabled ? .on : .off
                row.item.isEnabled = canToggle(rule, outlet: outlet)
                row.item.toolTip = rule.name + " · " + outlet.title
                (row.item.view as? MenuCommandView)?.syncState(detail)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func toggle(_ id: UUID) {
        let personal = model.personal
        var rules = personal.value.rules
        guard let index = rules.firstIndex(where: { $0.id == id }),
              canToggle(rules[index], outlet: model.outlet(rules[index].exit)) else { return }
        rules[index].enabled.toggle()
        let revision = personal.value.ruleSet.revision
        Task {
            do { try await personal.saveRules(rules, revision: revision) }
            catch {
                menu.cancelTracking()
                let alert = NSAlert()
                alert.messageText = String(localized: "个人规则保存失败", table: "Logs")
                alert.informativeText = sourceMessage(error)
                alert.runModal()
            }
        }
    }
}
