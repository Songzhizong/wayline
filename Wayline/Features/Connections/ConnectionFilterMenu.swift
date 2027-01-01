import SwiftUI
import WaylineApplication
import WaylineDomain

extension ConnectionFilter {
    // The result tabs, search field and quick toggles each have their own controls.
    var withoutMenuFilters: Self {
        var cleared = Self()
        cleared.query = query
        cleared.result = result
        cleared.startedSince = startedSince
        cleared.hideInternal = hideInternal
        return cleared
    }

    var hasMenuFilters: Bool { self != withoutMenuFilters }
}

/// Keep one native menu tree for the entire interaction. Periodic table updates
/// supply the next snapshot without replacing the submenu under the pointer.
struct ConnectionFilterMenu: NSViewRepresentable {
    @Binding var filter: ConnectionFilter
    @Binding var history: Bool
    let source: [Connection]

    func makeNSView(context: Context) -> FilterButton {
        let button = FilterButton()
        button.isBordered = false
        button.title = ""
        button.toolTip = String(localized: "筛选连接", table: "Connections")
        button.setAccessibilityLabel(String(localized: "筛选连接", table: "Connections"))
        button.target = button
        button.action = #selector(FilterButton.showFilters)
        return button
    }

    func updateNSView(_ button: FilterButton, context: Context) {
        button.makeMenu = makeMenu
    }

    final class FilterButton: NSButton {
        var makeMenu: (() -> NSMenu)?

        @objc func showFilters() {
            let point = NSPoint(x: 0, y: isFlipped ? bounds.maxY : bounds.minY)
            makeMenu?().popUp(positioning: nil, at: point, in: self)
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "筛选连接", table: "Connections"))
        menu.autoenablesItems = false
        func choices<Value: Equatable>(_ title: String, _ binding: Binding<Value?>,
                                       _ values: [(String, Value)]) {
            let submenu = menu.branch(title)
            submenu.command(String(localized: "全部"), checked: binding.wrappedValue == nil) { binding.wrappedValue = nil }
            for (label, value) in values {
                submenu.command(label, checked: binding.wrappedValue == value) { binding.wrappedValue = value }
            }
        }
        let origins = Connection.Origin.allCases.filter { !filter.hideInternal || $0 != .kernel }
        choices(String(localized: "规则来源", table: "Connections"), $filter.origin, origins.map { ($0.localizedTitle, $0) })
        var inbounds = [("TUN", "TUN"), ("HTTP", "HTTP"), ("SOCKS5", "SOCKS5")]
        if !filter.hideInternal { inbounds.append((String(localized: "内核内部"), "Inner")) }
        choices(String(localized: "入站"), $filter.inbound, inbounds)
        choices(String(localized: "协议"), $filter.transport, ["TCP", "UDP"].map { ($0, $0) })

        let visible = source.filter(filter.includesInTab)
        var sources = [String: String]()
        for row in visible { sources[row.sourceKey] = row.sourceLabel }
        let options = sources.map { ($0.value, $0.key) }.sorted { $0 < $1 }
        choices(String(localized: "来源"), $filter.sourceKey, options)
        let exits = menu.branch(String(localized: "出口"))
        exits.command(String(localized: "全部"), checked: filter.exit == nil) { filter.exit = nil }
        // The filter key is the raw name. Same-name exits can have different recorded regions.
        let groups = Dictionary(grouping: visible, by: \.exit.name)
        for name in groups.keys.sorted() {
            guard let rows = groups[name] else { continue }
            let region = rows.first?.exit.region
            let icon = rows.allSatisfy { $0.exit.region == region } ? region?.menuImage : nil
            let title = icon == nil ? name : MemberIdentity.displayName(name)
            exits.command(title, icon: icon, checked: filter.exit == name) { filter.exit = name }
        }
        choices(String(localized: "应用归属", table: "Connections"), $filter.identified, [(String(localized: "已识别"), true), (String(localized: "未知应用", table: "Connections"), false)])
        menu.command(String(localized: "仅看失败连接", table: "Connections")) {
            history = true
            var failures = filter.withoutMenuFilters
            failures.failedOnly = true
            filter = failures
        }
        menu.divide()
        menu.command(String(localized: "清除筛选"), enabled: filter.hasMenuFilters) {
            filter = filter.withoutMenuFilters
        }
        return menu
    }
}
