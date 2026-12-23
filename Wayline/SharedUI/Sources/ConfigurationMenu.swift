import SwiftUI

struct ConfigurationMenu<ID: Hashable>: View {
    enum Purpose { case active, browse }

    @Environment(\.wayline) private var theme
    let purpose: Purpose
    let choices: [ID]
    @Binding var selection: ID
    var reset: ID?
    let label: (ID) -> String

    var body: some View {
        let name = label(selection)
        let title = purpose == .active ? String(localized: "当前配置") : String(localized: "浏览配置")
        WaylinePickerMenu(style: .compact) {
            ConfigurationOptions(title: title, choices: choices, selection: $selection, reset: reset, label: label)
        } label: {
            if purpose == .browse {
                Text("浏览").foregroundStyle(theme.colors.muted)
            } else {
                Image(systemName: "square.3.layers.3d").foregroundStyle(theme.colors.accent)
            }
            Text(verbatim: name).font(theme.fonts.label)
        }
        .accessibilityLabel(title).accessibilityValue(name)
        .help(purpose == .active ? String(localized: "切换当前配置 · \(name)") : String(localized: "仅浏览配置，不改变当前使用的配置 · \(name)"))
    }
}

struct ConfigurationOptions<ID: Hashable>: View {
    let title: String
    let choices: [ID]
    @Binding var selection: ID
    let reset: ID?
    let label: (ID) -> String

    var body: some View {
        let profiles = choices.filter { $0 != reset }
        Picker(title, selection: $selection) {
            ForEach(profiles, id: \.self) { Text(verbatim: label($0)).tag($0) }
            if let reset, choices.contains(reset) {
                if !profiles.isEmpty { Divider() }
                Text(verbatim: label(reset)).tag(reset)
            }
        }.pickerStyle(.inline).labelsHidden()
    }
}
