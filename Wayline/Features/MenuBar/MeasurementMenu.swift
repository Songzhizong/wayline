import AppKit
import WaylineDomain

@MainActor
struct DelayLabel: Equatable {
    let text: String
    let tint: KernelSettings.SpeedTest.LatencyLevel?

    init(nodes: NodesViewModel, id: String, speed: KernelSettings.SpeedTest) {
        tint = nodes.latencyLevel(id, speed: speed)
        if nodes.pending.contains(id) {
            text = nodes.active.contains(id) ? "···" : String(localized: "等待")
        } else {
            text = nodes.delayText(id, untested: "—")
        }
    }

    func badge() -> NSImage? {
        guard let tint else { return nil }
        let metrics = WaylineTheme.standard.metrics.badge
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: metrics.menuFont, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let value = text as NSString
        let size = value.size(withAttributes: attributes)
        let image = NSImage(size: NSSize(width: ceil(size.width) + 2 * metrics.menuInset, height: metrics.menuHeight))
        image.lockFocus()
        tint.menuFill.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: image.size), xRadius: metrics.menuRadius, yRadius: metrics.menuRadius).fill()
        value.draw(at: NSPoint(x: metrics.menuInset, y: floor((metrics.menuHeight - size.height) / 2)), withAttributes: attributes)
        image.unlockFocus()
        return image
    }
}

@MainActor
final class MeasurementMenu {
    private let targets: [ProxyNode]
    private let model: OverviewModel
    private let profile: String
    private var rows: [(item: NSMenuItem, name: String, id: String, last: DelayLabel?)] = []
    private var problem = false
    private weak var retryItem: NSMenuItem?
    private lazy var test = MenuCommandView(String(localized: "延迟测速")) { [weak self] in self?.start(retryOnly: false) }
    private lazy var retry = MenuCommandView(String(localized: "重测失败节点")) { [weak self] in self?.start(retryOnly: true) }

    init(_ menu: NSMenu, model: OverviewModel, targets: [ProxyNode]) {
        self.model = model
        profile = model.profile
        var seen = Set<String>()
        self.targets = targets.filter { seen.insert($0.id).inserted }
        menu.command(String(localized: "延迟测速")) { [weak test] in _ = test?.accessibilityPerformPress() }.view = test
        retryItem = menu.command(String(localized: "重测失败节点")) { [weak retry] in _ = retry?.accessibilityPerformPress() }
        retryItem?.view = retry
    }

    func append(_ item: NSMenuItem, name: String, id: String) {
        rows.append((item, name, id, nil))
    }

    private func start(retryOnly: Bool) {
        let nodes = model.nodes
        if nodes.measuring {
            if retryOnly { nodes.cancelMeasurement() }
            return
        }
        guard model.profile == profile else { return }
        let selected = retryOnly ? targets.filter { nodes.needsRetry($0.id) } : targets
        guard !selected.isEmpty else { return }
        problem = false
        Task { [weak self, model] in
            do {
                _ = try await nodes.measure(selected, concurrency: model.settings.settings.kernel.speedTest.concurrency)
            } catch is CancellationError {} catch {
                self?.problem = true
                self?.refresh()
            }
        }
    }

    func refresh() {
        let nodes = model.nodes
        let speed = model.settings.settings.kernel.speedTest
        if nodes.measuring {
            test.update(String(localized: "测速中…"), "\(nodes.total - nodes.pending.count) / \(nodes.total)", enabled: false)
            retry.update(String(localized: "取消测速"))
            retryItem?.isHidden = false
        } else {
            let count = targets.count { nodes.needsRetry($0.id) }
            test.update(String(localized: "延迟测速"), problem ? String(localized: "测速未完成", table: "MenuBar") : "")
            retryItem?.isHidden = count == 0
            retry.update(String(localized: "重测失败节点"), count > 0 ? "\(count)" : "", enabled: count > 0)
        }
        for index in rows.indices {
            let row = rows[index]
            let label = DelayLabel(nodes: nodes, id: row.id, speed: speed)
            guard label != row.last else { continue }
            rows[index].last = label
            row.item.columns(row.name, label.text, style: .member, badge: label.badge())
            row.item.setAccessibilityLabel(row.name + "，" + nodes.delayText(row.id))
        }
    }
}
