import SwiftUI
import WaylineApplication
import WaylineDomain

extension LogCategory {
    var localizedTitle: String {
        switch self {
        case .proxy: String(localized: "logs.category.proxy", defaultValue: "Proxy", table: "Logs")
        case .configuration: String(localized: "logs.category.configuration", defaultValue: "Configuration", table: "Logs")
        default: NSLocalizedString(rawValue, comment: "")
        }
    }
}

extension LogLevel {
    var symbol: String {
        switch self {
        case .debug: "ant"
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error, .fatal: "xmark.circle"
        }
    }

    var tone: WaylineStatusTone {
        switch self {
        case .debug: .neutral
        case .info: .primary
        case .warning: .warning
        case .error, .fatal: .error
        }
    }

    func tint(_ theme: WaylineTheme.Resolved) -> Color { tone.color(theme.colors) }
}

extension LogEvent {
    var summary: String {
        guard let detail else { return message }
        let prefix = detail.transport.isEmpty ? detail.app : "[\(detail.transport)]"
        return "\(prefix) \(detail.target) → \(detail.exit) · \(message)"
    }
}

extension LogsView {
    func inspector(_ row: LogGroup, maximum: CGFloat) -> some View {
        let event = row.first
        let detail = event.detail
        let limit = min(maximum, height)
        return VStack(spacing: 0) {
            Capsule().fill(theme.colors.muted.opacity(0.6)).frame(width: 40, height: 4)
                .frame(maxWidth: .infinity).frame(height: 14).contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                    if dragStart == nil { dragStart = limit }
                    height = min(maximum, max(148, (dragStart ?? limit) - value.translation.height))
                }.onEnded { _ in dragStart = nil })
                .accessibilityLabel(String(localized: "调整详情高度", table: "Logs"))
                .accessibilityAdjustableAction { direction in
                    height = min(maximum, max(148, limit + (direction == .increment ? 24 : -24)))
                }
            HStack(spacing: theme.metrics.medium) {
                Label(event.message, systemImage: event.level.symbol)
                    .font(theme.fonts.cardTitle).foregroundStyle(theme.colors.ink, event.level.tint(theme))
                    .lineLimit(1)
                Spacer()
                Menu {
                    Button(String(localized: "复制完整记录", table: "Logs")) { copy([row.id], mode: .full) }
                    Button(String(localized: "复制脱敏记录", table: "Logs")) { copy([row.id], mode: .safe) }
                } label: {
                    Label(String(localized: "复制"), systemImage: "doc.on.doc")
                }.fixedSize().controlSize(.small)
                Divider().frame(height: 15)
                Button(String(localized: "关闭详情", table: "Logs"), systemImage: "xmark") { selection = []; focusRequest += 1 }
                    .buttonStyle(.waylineIcon).controlSize(.small).help(String(localized: "关闭详情", table: "Logs"))
            }.padding(.horizontal, theme.metrics.large).padding(.bottom, 9)
            Divider()
            WaylineScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: theme.metrics.large) {
                        VStack(spacing: 5) {
                            field(String(localized: "时间"), event.date.formatted(date: .numeric, time: .omitted) + " " + Self.clock.string(from: event.date))
                            if let detail {
                                field(String(localized: "应用"), detail.app)
                                field(String(localized: "目标"), detail.target)
                                field(String(localized: "命中规则"), detail.rule)
                            } else {
                                field(String(localized: "级别"), event.level.title)
                                if let sessionID = event.session { field(String(localized: "会话", table: "Logs"), String(sessionID.uuidString.prefix(8))) }
                            }
                        }
                        Divider()
                        VStack(spacing: 5) {
                            field(String(localized: "来源"), event.source == .app ? "Wayline" : event.source == .core ? "WaylineCore" : String(localized: "WaylineHelper（模拟）", table: "Logs"))
                            if let detail {
                                field(String(localized: "入口", table: "Logs"), detail.entry)
                                field(String(localized: "协议"), detail.transport)
                                if !detail.exit.isEmpty {
                                    let region = ServerRegion.identify(name: detail.exit)
                                    WaylineInfoRow(String(localized: "选择出口"), column: 76) {
                                        MemberLabel(detail.exit, region: region == .unknown ? nil : region)
                                    }
                                }
                            } else {
                                field(String(localized: "分类"), event.category.localizedTitle)
                                if let operation = event.operation { field(String(localized: "操作"), String(operation.uuidString.prefix(8))) }
                            }
                        }
                    }.textSelection(.enabled)
                    if let raw = event.isMihomo ? event.message : detail?.raw, !raw.isEmpty {
                        HStack(spacing: 14) {
                            Text("原始消息", tableName: "Logs")
                            Text(verbatim: raw).monospaced().fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
                            .background(theme.materials.control, in: RoundedRectangle(cornerRadius: 7))
                    }
                    if !row.repeats.isEmpty {
                        DisclosureGroup(String(localized: "共 \(row.all.count) 次", table: "Logs")) {
                            ForEach(row.all) { item in Text(Self.clock.string(from: item.date)).monospacedDigit() }
                        }.disclosureGroupStyle(WaylineDisclosureStyle())
                    }
                    HStack(spacing: theme.metrics.medium) { links(event) }.buttonStyle(.waylineGhost).controlSize(.small)
                }.padding(.horizontal, theme.metrics.large).padding(.vertical, 10)
            }.id(row.id)
        }.frame(height: limit).background(theme.materials.card).overlay(alignment: .top) { Divider() }
    }

    @ViewBuilder private func field(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            WaylineInfoRow(label, value: value, column: 76)
        }
    }

    @ViewBuilder func links(_ event: LogEvent) -> some View {
        switch event.link {
        case .configuration(let id):
            if session.subscriptions.items.contains(where: { $0.id == id }) {
                Button("查看配置来源") {
                    session.subscriptions.select(id)
                    session.navigation.destination = .subscriptions
                }
            }
        case .rule(let id):
            if session.overview.personal.value.rules.contains(where: { $0.id == id }) {
                Button("定位个人规则") {
                    session.overview.ruleJump = id
                    session.navigation.destination = .rules
                }
            }
        case .proxies:
            Button("查看代理") { session.navigation.destination = .proxies }
        case .setting(let field):
            Button("前往设置") { session.navigation.show(field) }
        case .connection(let id):
            let model = session.overview
            if let item = model.connections.active.first(where: { $0.id == id }) ??
                model.connections.recent.first(where: { $0.id == id }) {
                Button(String(localized: "查看相关连接", table: "Logs")) {
                    model.connectionJump = id
                    session.navigation.destination = .connections
                }
                if let rule = item.ruleID, model.personal.value.rules.contains(where: { $0.id == rule }) {
                    Button("定位个人规则") {
                        model.ruleJump = rule
                        session.navigation.destination = .rules
                    }
                }
                if let group = item.exit.groupID, item.profile == model.profile,
                   model.proxies.groups.contains(where: { $0.id == group }) {
                    Button("查看代理") {
                        model.proxyJump = group
                        session.navigation.destination = .proxies
                    }
                }
            }
        case nil: EmptyView()
        }
        if filter.operation != nil || filter.resource != nil || filter.session != nil {
            Button(String(localized: "显示全部日志", table: "Logs")) { scopeFilter { _ in } }
        } else {
            if let operation = event.operation,
               (archived || paused ? snapshot : session.logs.events).contains(where: { $0.id != event.id && $0.operation == operation }) {
                Button(String(localized: "筛选相关日志", table: "Logs")) { scopeFilter { $0.operation = operation } }
            }
            if archived, let sessionID = event.session {
                Button(String(localized: "同一会话", table: "Logs")) { scopeFilter { $0.session = sessionID } }
            }
            if let resource = event.resource {
                Button(String(localized: "同一资源", table: "Logs")) { scopeFilter { $0.resource = resource } }
            }
        }
    }

    private func scopeFilter(_ configure: (inout LogFilter) -> Void) {
        var value = LogFilter()
        if archived {
            value.period = filter.period
            value.start = filter.start
            value.end = filter.end
        }
        configure(&value)
        filter = value
    }
}

// Listen only to user scrolling. Programmatic jumps and split resizing must not disable follow.
struct LogScrollObserver: NSViewRepresentable {
    let changed: (Bool) -> Void
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.changed = changed }

    final class Anchor: NSView {
        var changed: ((Bool) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                name: NSScrollView.didLiveScrollNotification, object: nil)
        }
        @objc private func scrolled(_ note: Notification) {
            guard let scroll = note.object as? NSScrollView, scroll.window === window,
                  let doc = scroll.documentView, convert(bounds, to: nil).contains(scroll.convert(scroll.bounds, to: nil).centerPoint)
            else { return }
            changed?(scroll.documentVisibleRect.maxY >= doc.bounds.maxY - 2)
        }
    }
}

private extension CGRect {
    var centerPoint: CGPoint { CGPoint(x: midX, y: midY) }
}
