import SwiftUI

struct WaylineBrandLogo: View {
    let size: CGFloat
    private static let image: Image = {
        guard let file = Bundle.main.url(forResource: "WaylineBrand", withExtension: "png"),
              let logo = NSImage(contentsOf: file) else { return Image(systemName: "cat.fill") }
        return Image(nsImage: logo)
    }()

    var body: some View {
        Self.image
            .resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
