import SwiftUI

struct ExitFlag: View {
    @Environment(\.wayline) private var theme
    let country: String
    let size: CGFloat

    static func image(for country: String) -> NSImage? {
        NSImage(named: "Flag-" + country.lowercased())
    }

    var body: some View {
        Group {
            if let flag = Self.image(for: country) {
                Image(nsImage: flag).renderingMode(.original).resizable()
                    .interpolation(.high).scaledToFill()
            } else {
                Image(systemName: "globe").resizable().scaledToFit()
                    .foregroundStyle(theme.colors.muted)
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().strokeBorder(theme.materials.controlBorder, lineWidth: 0.5))
        .fixedSize()
        .accessibilityHidden(true)
    }
}
