import SwiftUI
import WaylineDomain

struct ServiceIconPicker: View {
    @Binding var target: ServiceTarget
    @ViewState private var open = false

    private static let symbols = [
        ("globe", String(localized: "地球", table: "Overview")),
        ("server.rack", String(localized: "服务器")),
        ("network", String(localized: "网络")),
        ("cloud", String(localized: "云", table: "Overview")),
        ("building.2", String(localized: "办公楼", table: "Overview"))
    ]

    private var selectedTitle: String {
        guard let icon = target.icon else { return String(localized: "自动") }
        return Self.symbols.first { $0.0 == icon }?.1
            ?? BrandIcon.brands.first { $0.id == icon }?.title ?? icon
    }

    var body: some View {
        Button { open.toggle() } label: {
            WaylinePickerLabel {
                Text("图标")
                if target.icon == nil { Text("自动") }
                else { ServiceIcon(item: target, size: 18) }
            }
        }
        .buttonStyle(WaylinePickerButtonStyle(style: .standard))
        .accessibilityLabel("图标").accessibilityValue(selectedTitle).help(selectedTitle)
        .popover(isPresented: $open, arrowEdge: .trailing) {
            IconPanel(symbols: Self.symbols, selected: target.icon) { value in
                target.icon = value
                open = false
            }
        }
    }
}

private struct IconPanel: View {
    @Environment(\.wayline) private var theme
    @ViewState private var query = ""
    @ViewState private var hovered: String?
    let symbols: [(String, String)]
    let selected: String?
    let select: (String?) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let brands = BrandIcon.brands.filter { $0.matches(search) }
        let general = symbols.filter { search.isEmpty || $0.1.localizedCaseInsensitiveContains(search)
            || $0.0.localizedCaseInsensitiveContains(search) }
        VStack(alignment: .leading, spacing: 8) {
            WaylineSearchField(title: String(localized: "搜索图标…", table: "Overview"),
                               query: $query, autofocus: true)
                .onSubmit {
                    guard !search.isEmpty else { return }
                    if let id = general.first?.0 ?? brands.first?.id { select(id) }
                }
                .submitScope()
            Button { select(nil) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "wand.and.stars").font(.title3).foregroundStyle(theme.colors.accent)
                    Text("自动识别", tableName: "Overview")
                    Spacer()
                    if selected == nil {
                        Image(systemName: "checkmark").foregroundStyle(theme.colors.accent)
                    }
                }.padding(.horizontal, 6).frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.waylineRow)
            .accessibilityAddTraits(selected == nil ? .isSelected : [])
            Divider()
            if !general.isEmpty {
                Text("通用图标", tableName: "Overview").font(theme.fonts.formLabel)
                LazyVGrid(columns: columns) {
                    ForEach(general, id: \.0) { id, title in
                        tile(id, title: title) {
                            Image(systemName: id).font(.system(size: 21)).foregroundStyle(theme.colors.accent)
                        }
                    }
                }
                Divider()
            }
            if !brands.isEmpty {
                HStack(spacing: 6) {
                    Text("品牌图标", tableName: "Overview").font(theme.fonts.formLabel)
                    Text(verbatim: String(brands.count)).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                }
                ScrollViewReader { proxy in
                    WaylineScrollView(parentInset: 14) {
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(brands) { brand in
                                tile(brand.id, title: brand.title) {
                                    BrandLogo(brand.id)?.frame(width: 24, height: 24)
                                }
                            }
                        }
                    }
                    .onAppear {
                        if let selected, brands.contains(where: { $0.id == selected }) {
                            proxy.scrollTo(selected, anchor: .center)
                        }
                    }
                }.id(search)
            } else if general.isEmpty {
                WaylineEmptyState(title: String(localized: "没有匹配项"), size: .compact)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if brands.isEmpty { Spacer(minLength: 0) }
        }
        .padding(14).frame(width: 340, height: 442, alignment: .topLeading)
    }

    private func tile(_ id: String, title: String, @ViewBuilder artwork: () -> some View) -> some View {
        let active = selected == id
        let shape = RoundedRectangle(cornerRadius: 8)
        return Button { select(id) } label: {
            artwork()
                .frame(width: 40, height: 40)
                .background(active ? theme.colors.accent.opacity(0.15) : Color.primary.opacity(hovered == id ? 0.08 : 0), in: shape)
                .overlay { if active { shape.strokeBorder(theme.colors.accent, lineWidth: 1.5) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = id } else if hovered == id { hovered = nil }
        }
        .help(title).accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
