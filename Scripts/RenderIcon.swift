import AppKit

@main
enum RenderIcon {
    static func render(_ pixels: Int, dock: Bool, to file: String) throws {
        let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let scale = CGFloat(pixels) / 100
        context.scaleBy(x: scale, y: scale)
        if dock {
            // Center an 824 px tile on the 1024 px macOS icon canvas.
            let tileScale: CGFloat = 824.0 / 1024
            let inset = 50 * (1 - tileScale)
            context.translateBy(x: inset, y: inset)
            context.scaleBy(x: tileScale, y: tileScale)
            context.setFillColor(WaylineCat.blue)
            context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                                   cornerWidth: 23, cornerHeight: 23, transform: nil))
            context.fillPath()
        }
        WaylineCat.draw(in: context, center: CGPoint(x: 50, y: 50), height: dock ? 57 : 78,
                        color: dock ? .white : WaylineCat.blue)
        let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(filePath: file), options: .atomic)
    }

    static func main() throws {
        try render(1024, dock: true, to: "Design/Brand/Wayline.png")
        try render(256, dock: false, to: "Wayline/Resources/WaylineBrand.png")
        let directory = "Wayline/Resources/Assets.xcassets/AppIcon.appiconset"
        for size in [16, 32, 128, 256, 512] {
            for scale in 1...2 {
                let suffix = scale == 2 ? "@2x" : ""
                try render(size * scale, dock: true, to: "\(directory)/icon_\(size)x\(size)\(suffix).png")
            }
        }
    }
}
