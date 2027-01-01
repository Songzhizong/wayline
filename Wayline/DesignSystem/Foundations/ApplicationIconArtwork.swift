import SwiftUI

/// Keep the measured scale with the original image so different icon sizes can reuse it.
@MainActor
final class ApplicationIconArtwork {
    private let image: NSImage
    private let scale: CGFloat

    init(_ image: NSImage) {
        self.image = image
        scale = Self.visibleScale(of: image)
    }

    func view(size: CGFloat) -> some View {
        Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            .frame(width: size * scale, height: size * scale)
            .frame(width: size, height: size)
    }

    /// Match the 62/64 visible span of Wayline artwork, ignoring soft shadows.
    private static func visibleScale(of image: NSImage) -> CGFloat {
        let side = 64
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        var proposed = bounds
        guard let source = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
              let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        bitmap.draw(source, in: bounds)
        return withExtendedLifetime(bitmap) {
            guard let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return 1 }
            var left = side, top = side, right = -1, bottom = -1
            for y in 0..<side {
                for x in 0..<side where pixels[(y * side + x) * 4 + 3] >= 128 {
                    left = min(left, x)
                    right = max(right, x)
                    top = min(top, y)
                    bottom = max(bottom, y)
                }
            }
            let span = max(right - left, bottom - top) + 1
            guard span > 0 else { return 1 }
            return min(1.22, max(1, 62 / CGFloat(span)))
        }
    }
}

@MainActor
enum ProcessArtwork {
    static let unknown = image("SourceUnknown")
    static let terminal = image("SourceTerminal")
    static let core = image("SourceCore")
    static let application = image("SourceApplication")

    private static func image(_ name: String) -> Image {
        let artwork = Bundle.main.url(forResource: name, withExtension: "svg")
            .flatMap(NSImage.init(contentsOf:))
        return (artwork.map { Image(nsImage: $0) } ?? Image(systemName: "app.fill"))
            .renderingMode(.original).resizable().interpolation(.high)
    }
}
