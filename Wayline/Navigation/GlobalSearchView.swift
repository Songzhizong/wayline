import SwiftUI
import WaylineDomain

@MainActor @Observable
final class GlobalSearch {
    var query = "" { didSet { selection = nil } }
    var selection: SearchTarget?
    var focus = 0
    var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func move(_ delta: Int, in rows: [SearchResult]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection } ?? -1
        selection = rows[min(max(0, index + delta), rows.count - 1)].id
    }
}

struct GlobalSearchCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let session: AppSession

    private func search() {
        guard session.panel.canNavigateFromMenu else { return }
        session.navigation.searchRequested = true
        session.panel.present { openWindow(id: "main") }
    }

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(String(localized: "全局搜索", table: "Navigation"), action: search)
                .keyboardShortcut("k")
        }
    }
}

struct GlobalSearchField: View {
    @Bindable var search: GlobalSearch
    let rows: [SearchResult]
    let open: (SearchResult) -> Void
    @ViewState private var focused = false
    @ViewState private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var title: String { String(localized: "搜索", table: "Navigation") }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .onTapGesture { search.focus += 1 }
            SearchResultEditor(title: title, query: $search.query, focused: $focused, navigation: .init(
                focusRequest: search.focus,
                move: { search.move($0, in: rows) },
                submit: {
                    if let result = rows.first(where: { $0.id == search.selection }) ?? rows.first { open(result) }
                }
            ), skipInitialFocus: true)
            if !search.query.isEmpty {
                Button { search.query = ""; search.focus += 1 } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel(String(localized: "清除搜索"))
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10).frame(height: 29)
        .background {
            if #available(macOS 26, *) {
                Capsule().fill(.clear).glassEffect(.regular, in: Capsule())
            } else {
                Capsule().fill(.regularMaterial)
                    .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
            }
        }
        .overlay {
            Capsule(style: .circular).strokeBorder(.secondary.opacity(0.28), lineWidth: 0.5)
                .clipShape(Capsule(style: .circular)).allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.05), radius: 5, y: 2)
        .overlay {
            if focused {
                Capsule(style: .circular)
                    .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                    .clipShape(Capsule(style: .circular))
                    .padding(-3)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .trailing) {
            if search.query.isEmpty && !focused {
                Text(verbatim: "⌘K")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.trailing, 10).allowsHitTesting(false).accessibilityHidden(true)
                    .opacity(hovered ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovered)
            }
        }
        .onHover { hovered = $0 }
        .help(String(localized: "全局搜索 (⌘K)", table: "Navigation"))
        .padding(.horizontal, 10).padding(.vertical, 9)
    }
}

struct GlobalSearchResults: View {
    let search: GlobalSearch
    @Environment(\.wayline) private var theme
    let rows: [SearchResult]
    let open: (SearchResult) -> Void

    var body: some View {
        if rows.isEmpty {
            Text("没有匹配的结果", tableName: "Navigation")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            result(row, selected: search.selection == row.id)
                        }
                    }.padding(.horizontal, 10)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: search.selection) { _, id in
                    if let id { reader.scrollTo(id) }
                }
                .onChange(of: search.query) {
                    if let first = rows.first { reader.scrollTo(first.id, anchor: .top) }
                }
            }
        }
    }

    private func result(_ row: SearchResult, selected: Bool) -> some View {
        Button { open(row) } label: {
            HStack(alignment: .top, spacing: 7) {
                switch row.id {
                case .guide: WaylineSymbolTile(symbol: "book", color: .blue)
                case .setting(.capture): WaylineSymbolTile(symbol: "display", color: .blue)
                case .setting(.ports): WaylineSymbolTile.localProxy
                case .group: RoutingGlyph.group.icon(20)
                case .resource(_, let key) where key.hasPrefix("group:"): RoutingGlyph.group.icon(20)
                case .resource, .node: WaylineSymbolTile(symbol: Destination.proxies.icon, color: .indigo)
                case .service: RoutingGlyph.service.icon(theme.metrics.navigationIcon)
                default: WaylineSymbolTile(symbol: row.id.page.icon, color: row.id.page.sidebarColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.title).font(theme.fonts.navigation)
                        .lineLimit(2).truncationMode(.middle)
                    Text(verbatim: row.detail).font(theme.fonts.compactBody)
                        .lineLimit(2).truncationMode(.middle)
                        .foregroundStyle(selected ? Color.white.opacity(0.85) : .secondary)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .foregroundStyle(selected ? Color.white : .primary)
            .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        .help([row.title, row.detail].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}
