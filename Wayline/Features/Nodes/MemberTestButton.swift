import SwiftUI
import WaylineDomain

struct MemberTestButton: View {
    @Environment(\.wayline) private var theme
    @ViewState private var more = false
    let saved: [ServiceTarget]
    let current: ServiceTarget?
    let title: String
    let count: Int
    let start: (ServiceTarget?) -> Void

    private var targets: [ServiceTarget] {
        let addresses = Set(saved.map(\.address))
        return saved + ServiceTarget.presets.filter { !addresses.contains($0.address) }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.buttonRadius)
        HStack(spacing: 0) {
            Button { start(current) } label: {
                WaylinePickerLabel(showsIndicator: false) {
                    if let current {
                        ServiceIcon(item: current, size: 16)
                        Text(verbatim: current.name).frame(maxWidth: 128)
                    } else {
                        Label(title, systemImage: "speedometer")
                    }
                }
            }
            .buttonStyle(WaylinePickerButtonStyle(style: .inline))
            .padding(.horizontal, theme.metrics.fieldInset)
            .help(String(localized: "测试当前结果中的 \(count) 个节点", table: "Nodes"))
            Divider().frame(height: 17)
            MemberTargetMenu(targets: Array(targets.prefix(5)), current: current, start: start, more: { more = true })
                .frame(width: 28, height: theme.metrics.fieldHeight)
        }
        .fixedSize().background { shape.fill(theme.materials.control).strokeBorder(theme.materials.controlBorder) }
        .popover(isPresented: $more) {
            MemberTargetPicker(targets: targets, current: current) { target in
                more = false
                start(target)
            }
        }
    }
}

/// Keep the checkmark and the brand image in separate native menu columns.
struct MemberTargetMenu: NSViewRepresentable {
    let targets: [ServiceTarget]
    let current: ServiceTarget?
    let start: (ServiceTarget?) -> Void
    let more: () -> Void

    final class Trigger: NSButton {
        var makeMenu: (() -> NSMenu)?

        @objc func showTargets() {
            let point = NSPoint(x: 0, y: isFlipped ? bounds.maxY : bounds.minY)
            makeMenu?().popUp(positioning: nil, at: point, in: self)
        }
    }

    func makeNSView(context: Context) -> Trigger {
        let button = Trigger()
        button.title = ""
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(String(localized: "按服务测速", table: "Nodes"))
        button.target = button
        button.action = #selector(Trigger.showTargets)
        return button
    }

    func updateNSView(_ button: Trigger, context: Context) {
        button.isEnabled = context.environment.isEnabled
        let scheme = context.environment.colorScheme
        button.makeMenu = { makeMenu(scheme: scheme) }
    }

    func makeMenu(scheme: ColorScheme) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.command(String(localized: "常规测速", table: "Nodes"),
                     icon: NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil),
                     checked: current == nil) { start(nil) }
        menu.divide()
        menu.addItem(.sectionHeader(title: String(localized: "按服务测速", table: "Nodes")))
        for target in targets {
            let renderer = ImageRenderer(content: ServiceIcon(item: target, size: 16).environment(\.colorScheme, scheme))
            renderer.scale = 2
            let icon = renderer.nsImage ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            menu.command(target.name, icon: icon, checked: current?.id == target.id) { start(target) }
        }
        menu.divide()
        menu.command(String(localized: "更多服务…", table: "Nodes"),
                     icon: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)) { more() }
        return menu
    }
}

private struct MemberTargetPicker: View {
    @Environment(\.wayline) private var theme
    @ViewState private var query = ""
    @FocusState private var focused: Bool
    let targets: [ServiceTarget]
    let current: ServiceTarget?
    let select: (ServiceTarget) -> Void

    var body: some View {
        let results = targets.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
            || $0.address.localizedCaseInsensitiveContains(query) }
        VStack {
            WaylineSearchField(title: selectionText("搜索服务或域名"), query: $query, focus: $focused)
                .onSubmit { if let first = results.first { select(first) } }
            if results.isEmpty {
                WaylineEmptyState(title: String(localized: "没有匹配的服务", table: "Nodes"))
            } else {
                List(results) { target in
                    Button { select(target) } label: {
                        HStack {
                            ServiceIcon(item: target, size: 18)
                            Text(verbatim: target.name)
                            Spacer()
                            Text(URL(string: target.address)?.host() ?? "").foregroundStyle(theme.colors.muted)
                            if current?.id == target.id { Image(systemName: "checkmark").foregroundStyle(theme.colors.accent) }
                        }.lineLimit(1).contentShape(Rectangle())
                    }.buttonStyle(.waylineRow)
                }.listStyle(.plain).scrollContentBackground(.hidden)
            }
        }.padding().frame(width: 350, height: 330).onAppear { focused = true }
    }
}
