import SwiftUI
import WaylineDomain

struct ExitFlag: View {
    @Environment(\.wayline) private var theme
    let country: String
    let size: CGFloat

    static func image(for country: String) -> NSImage? {
        NSImage(named: "Flag-" + country.lowercased())
    }

    var body: some View {
        Group {
            if let flag = ServerRegion.country(country).regionImage {
                Image(nsImage: flag).renderingMode(.original).resizable()
                    .interpolation(.high).scaledToFill()
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().strokeBorder(theme.materials.controlBorder, lineWidth: 0.5))
        .fixedSize()
        .accessibilityHidden(true)
    }
}
