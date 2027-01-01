import SwiftUI

struct LANSourceIcon: View {
    let size: CGFloat
    private static let artwork = Bundle.main.url(forResource: "LANSource", withExtension: "svg")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        if let image = Self.artwork {
            Image(nsImage: image).renderingMode(.original).resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}
