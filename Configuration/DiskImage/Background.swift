import AppKit

let frame = NSRect(x: 0, y: 0, width: 600, height: 440)
let image = NSImage(size: frame.size)
for scale in [1, 2] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600 * scale, pixelsHigh: 440 * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = frame.size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGradient(starting: NSColor(srgbRed: 0.90, green: 0.95, blue: 1, alpha: 1),
               ending: NSColor(srgbRed: 0.98, green: 0.99, blue: 1, alpha: 1))!.draw(in: frame, angle: 80)
    func label(_ string: String, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight) {
        let text = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: NSColor(srgbRed: 0.14, green: 0.24, blue: 0.39, alpha: 1)])
        text.draw(at: NSPoint(x: (600 - text.size().width) / 2, y: y))
    }
    label("安装 Wayline", 382, 24, .semibold)
    label("将 Wayline 拖入右侧的“应用程序”文件夹", 191, 15, .medium)
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 268, y: 300))
    arrow.line(to: NSPoint(x: 332, y: 300))
    arrow.move(to: NSPoint(x: 318, y: 314))
    arrow.line(to: NSPoint(x: 332, y: 300))
    arrow.line(to: NSPoint(x: 318, y: 286))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 4
    NSColor(srgbRed: 0.15, green: 0.45, blue: 0.91, alpha: 1).setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    image.addRepresentation(rep)
}
try image.tiffRepresentation!.write(to: URL(fileURLWithPath: CommandLine.arguments.last!))
