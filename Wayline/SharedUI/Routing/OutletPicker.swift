import SwiftUI
import WaylineDomain

extension MemberLabel {
    static func loadedOutlet(_ id: String, name: String, local: LocalProxy?) -> MemberLabel {
        guard !id.hasPrefix("group:"), let loaded = local?.outlets[id] else { return MemberLabel(name) }
        let region = local?.outletRegions[id] ?? ServerRegion.identify(name: loaded)
        return MemberLabel(name, region: region == .unknown ? nil : region, size: 15)
    }
}

/// Service checks and DNS share the running configuration's outlet IDs.
struct OutletPicker: View {
    let title: String
    @Binding var selection: String
    let choices: [(String, String)]
    let local: LocalProxy?
    var inline = false

    var body: some View {
        let current = choices.first { $0.0 == selection }?.1 ?? String(localized: "出口不可用")
        WaylineFormField(title: title, inline: inline) {
            WaylinePickerMenu(style: .standard, fillsWidth: true) {
                Picker(title, selection: $selection) {
                    ForEach(choices, id: \.0) { id, name in
                        MemberLabel.loadedOutlet(id, name: name, local: local).menuItem.tag(id)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                MemberLabel.loadedOutlet(selection, name: current, local: local)
            }
            .accessibilityLabel(title).accessibilityValue(current).help(current)
        }
    }
}
