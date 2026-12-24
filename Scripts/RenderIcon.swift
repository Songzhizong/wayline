import AppKit

@main
enum RenderIcon {
    static func render(_ pixels: Int, dock: Bool, development: Bool = false, to file: String) throws {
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
            context.setFillColor(development ? WaylineCat.orange : WaylineCat.blue)
            context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                                   cornerWidth: 23, cornerHeight: 23, transform: nil))
            context.fillPath()
        }
        if development {
            let scale: CGFloat = 80 / 22
            context.translateBy(x: 50, y: 50)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -11, y: -11.25)
            WaylineCat.drawEngineer(in: context, color: .white)
        } else {
            WaylineCat.draw(in: context, center: CGPoint(x: 50, y: 50), height: dock ? 57 : 78,
                            color: dock ? .white : WaylineCat.blue)
        }
        let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(filePath: file), options: .atomic)
    }

    static func main() throws {
        try render(1024, dock: true, to: "Design/Brand/Wayline.png")
        try render(256, dock: false, to: "Wayline/Resources/WaylineBrand.png")
        let assets = "Wayline/Resources/Assets.xcassets"
        for size in [16, 32, 128, 256, 512] {
            for scale in 1...2 {
                let suffix = scale == 2 ? "@2x" : ""
                let name = "icon_\(size)x\(size)\(suffix).png"
                try render(size * scale, dock: true, to: "\(assets)/AppIcon.appiconset/\(name)")
                try render(size * scale, dock: true, development: true, to: "\(assets)/AppIconDev.appiconset/\(name)")
            }
        }
    }
}
