import SwiftUI

struct WaylineBrandLogo: View {
    let size: CGFloat
    private static let image: Image = {
        #if DEBUG
        let logo = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            WaylineCat.drawEngineer(in: context, color: WaylineCat.orange)
            return true
        }
        #else
        guard let file = Bundle.main.url(forResource: "WaylineBrand", withExtension: "png"),
              let logo = NSImage(contentsOf: file) else { return Image(systemName: "cat.fill") }
        #endif
        return Image(nsImage: logo)
    }()

    var body: some View {
        Self.image
            .resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
