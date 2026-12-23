import SwiftUI

/// Renders the small set of bundled Tabler SVGs used by the native interface.
struct TablerIcon: View {
    let name: String
    var size: CGFloat = 20
    var color: Color?

    private static var images: [String: NSImage] = [:]

    private static func image(named name: String) -> NSImage? {
        if let image = images[name] { return image }
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        images[name] = image
        return image
    }

    var body: some View {
        Group {
            if let image = Self.image(named: name) {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "questionmark.square.dashed")
                    .resizable()
                    .scaledToFit()
            }
        }
        .foregroundStyle(color ?? .primary)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
