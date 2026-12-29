import SwiftUI

struct WaylineSearchPicker: View {
    @Environment(\.wayline) private var theme
    let title, placeholder: String
    var choices: [String] = []
    @Binding var selection: String
    var compact = false
    var sections: [(String, [String])] = []
    var labels: [String: String] = [:]
    var showsKey = true
    var selectsSingleResultOnSubmit = false
    var allowEmpty = true
    var maskSelection = false
    var itemLabel: ((String, String) -> AnyView)?
    @ViewState private var open = false
    @ViewState private var search = ""

    private func display(_ key: String) -> String {
        if key.contains("://") { return "••••" }
        if let label = labels[key] { return showsKey ? label + " · " + key : label }
        return key.isEmpty ? placeholder : key
    }

    private var matches: [(String, [String])] {
        let groups = sections.isEmpty ? [("", choices)] : sections
        return groups.compactMap { name, values in
            let items = values.filter {
                !$0.contains("://") && (search.isEmpty || display($0).localizedCaseInsensitiveContains(search)
                    || name.localizedCaseInsensitiveContains(search))
            }
            return items.isEmpty ? nil : (name, items)
        }
    }

    @ViewBuilder private func label(_ key: String, _ title: String) -> some View {
        if let itemLabel, !key.isEmpty, title != "••••" {
            itemLabel(key, title)
        } else {
            Text(verbatim: title)
        }
    }

    private func option(_ value: String, title: String) -> some View {
        Button {
            selection = value
            open = false
        } label: {
            HStack {
                label(value, title)
                Spacer()
                if selection == value { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.waylineGhost).controlSize(.small)
        .accessibilityAddTraits(selection == value ? .isSelected : [])
    }

    var body: some View {
        WaylineFormField(title: compact ? nil : title, inline: true) {
            if !compact { Spacer() }
            let value = compact ? title : (maskSelection ? "••••" : display(selection))
            let style: WaylinePickerStyle = compact ? .compact : .standard
            Button {
                search = ""
                open = true
            } label: {
                WaylinePickerLabel(style: style) { label(compact || maskSelection ? "" : selection, value) }
            }
            .buttonStyle(WaylinePickerButtonStyle(style: style))
            .accessibilityLabel(title).accessibilityValue(value).help(value)
            .popover(isPresented: $open) {
                VStack(alignment: .leading) {
                    let results = matches
                    WaylineSearchField(title: String(localized: "搜索名称"), query: $search, label: title, autofocus: true)
                        .onSubmit {
                            guard selectsSingleResultOnSubmit, !search.isEmpty, results.count == 1, results[0].1.count == 1 else { return }
                            selection = results[0].1[0]
                            open = false
                        }
                    if allowEmpty {
                        option("", title: placeholder)
                    }
                    if results.isEmpty { WaylineEmptyState(title: search.isEmpty ? String(localized: "暂无可选项") : String(localized: "没有匹配项"), size: .compact, reset: search.isEmpty ? nil : .init(searchOnly: true) { search = "" }) }
                    WaylineScrollView(parentInset: theme.metrics.large) {
                        LazyVStack(alignment: .leading) {
                            ForEach(results.indices, id: \.self) { i in
                                let group = results[i]
                                if !group.0.isEmpty { Text(group.0).font(.caption).foregroundStyle(.secondary) }
                                ForEach(group.1.indices, id: \.self) { j in
                                    let item = group.1[j]
                                    option(item, title: display(item))
                                }
                            }
                        }
                    }.frame(maxHeight: 240)
                }.padding(theme.metrics.large).frame(width: 330)
            }
        }
    }
}
