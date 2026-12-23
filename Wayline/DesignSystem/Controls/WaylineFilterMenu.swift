import SwiftUI

struct WaylineFilterMenu<Options: View>: View {
    let title: String
    var style: WaylinePickerStyle = .compact
    @ViewBuilder let options: () -> Options

    var body: some View {
        WaylinePickerMenu(style: style, options: options) { Text(verbatim: title) }
    }
}
