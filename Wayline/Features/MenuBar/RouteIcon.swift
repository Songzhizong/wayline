import AppKit
import WaylineApplication
import WaylineDomain

/// A single template keeps the alignment and foreground color consistent across menu bar appearances.
struct RouteIcon: Sendable, Equatable {
    struct Rates: Sendable, Equatable {
        let up, down: String
    }

    let blocked: Bool
    let statusTitle: String
    let waiting: Bool
    let phase: PowerSession.Phase
    let capture: CaptureMode
    let reduceMotion: Bool
    let cat: Bool
    let singleLine: Bool
    let caption: String
    let notice: String
    let simulated: Bool
    let rates: Rates?

    @MainActor
    init(model: OverviewModel, sample: (down: Double, up: Double)?, reduceMotion: Bool) {
        notice = model.runtimeNotice
        simulated = model.local == nil
        blocked = model.settings.portBlock != nil || model.settings.startBlock?.issues.isEmpty == false
        statusTitle = model.statusTitle
        waiting = model.settings.awaitingStart || model.acquiringProxy || model.waitingForNetwork || model.waitingForProxy || model.local?.capture?.uncertain == true
        phase = model.power.phase
        capture = model.tunEnabled ? .tun : .system
        self.reduceMotion = reduceMotion
        let appearance = model.settings.settings.appearance
        singleLine = appearance.singleLine
        var parts: [String] = []
        if appearance.showsMode { parts.append(model.mode.localizedTitle) }
        if appearance.showsNode {
            let node = switch model.mode {
            case .direct: String(localized: "直连")
            case .global: model.global.result.label
            case .rule: model.exit(.primary)?.name ?? String(localized: "按规则分流", table: "MenuBar")
            }
            if parts.last != node { parts.append(node.count > 14 ? String(node.prefix(13)) + "…" : node) }
        }
        caption = parts.joined(separator: " · ")
        if appearance.showsRates, let sample, model.started != nil {
            rates = Rates(up: appearance.menuRate(sample.up), down: appearance.menuRate(sample.down))
        } else {
            rates = appearance.showsRates && !appearance.hideStoppedRates ? Rates(up: "—", down: "—") : nil
        }
        cat = blocked || waiting || phase == .failed || appearance.showsCat || (rates == nil && caption.isEmpty)
    }

    var label: String {
        var parts = ["Wayline"]
        if simulated { parts.append(String(localized: "模拟")) }
        parts += [statusTitle, notice]
        if !caption.isEmpty { parts.append(caption) }
        if phase == .running || phase == .localOnly {
            if phase == .running { parts.append(capture.localizedTitle) }
            if let rates { parts.append(String(localized: "上传 \(rates.up)，下载 \(rates.down)", table: "MenuBar")) }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func image() -> NSImage {
        let rateWidth: CGFloat = rates == nil ? 0 : (singleLine ? 136 : 46)
        let captionWidth: CGFloat = caption.isEmpty ? 0 :
            ceil((caption as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width) + 8
        let start: CGFloat = cat ? 26 : 0
        let size = NSSize(width: start + rateWidth + captionWidth, height: 22)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            if cat { drawCat(context) }
            if let rates {
                if singleLine {
                    draw("↑" + rates.up, x: start + 65, center: 11, size: 11, trailing: true)
                    draw("↓" + rates.down, x: start + rateWidth, center: 11, size: 11, trailing: true)
                } else {
                    draw(rates.up, x: start + rateWidth, center: 16.25, size: 9, trailing: true)
                    draw(rates.down, x: start + rateWidth, center: 5.75, size: 9, trailing: true)
                }
            }
            draw(caption, x: start + rateWidth + 4, center: 11, size: 12)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func draw(_ text: String, x: CGFloat, center: CGFloat, size: CGFloat, trailing: Bool = false) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let baseline = center - (font.ascender + font.descender) / 2
        let origin = trailing ? x - (text as NSString).size(withAttributes: attributes).width : x
        (text as NSString).draw(at: NSPoint(x: origin, y: baseline + font.descender), withAttributes: attributes)
    }

    private func drawCat(_ ctx: CGContext) {
        let eyes: WaylineCat.Eyes
        let alpha: CGFloat
        switch phase {
        case .stopped:
            (eyes, alpha) = (.closed, 0.42)
        case .starting(let frame):
            eyes = reduceMotion ? .open : frame == 2 ? .closed : .blinking
            alpha = reduceMotion ? 0.7 : 0.35 + CGFloat(frame) * 0.18
        case .running:
            (eyes, alpha) = (.open, 1)
        case .localOnly:
            (eyes, alpha) = (.open, 0.48)
        case .failed:
            (eyes, alpha) = (.open, 1)
        }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { ctx.endTransparencyLayer() }
        #if DEBUG
        WaylineCat.drawEngineer(in: ctx, color: .black, alpha: alpha, eyes: eyes)
        #else
        WaylineCat.draw(in: ctx, center: CGPoint(x: 10, y: 11.5), height: 15,
                        color: CGColor(gray: 0, alpha: alpha), eyes: eyes)
        #endif

        let gap: CGFloat = 1.1
        ctx.translateBy(x: 20.5, y: 7)
        ctx.setFillColor(gray: 0, alpha: 1)
        if waiting {
            let badge = CGRect(x: -5, y: -5, width: 10, height: 10)
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: badge.insetBy(dx: -gap, dy: -gap))
            ctx.setBlendMode(.normal)
            ctx.fillEllipse(in: badge)
            ctx.setBlendMode(.clear)
            ctx.setLineWidth(1.3)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: -1.6, y: 1.6))
            ctx.addCurve(to: CGPoint(x: 1.6, y: 1.6), control1: .init(x: -1.5, y: 3.6),
                         control2: .init(x: 1.6, y: 3.6))
            ctx.addCurve(to: CGPoint(x: 0, y: -0.9), control1: .init(x: 1.6, y: 0.3),
                         control2: .init(x: 0, y: 0.3))
            ctx.strokePath()
            ctx.fillEllipse(in: CGRect(x: -0.75, y: -3.35, width: 1.5, height: 1.5))
        } else if blocked || phase == .failed {
            let ring = CGRect(x: -5, y: -5, width: 10, height: 10)
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: ring.insetBy(dx: -gap, dy: -gap))
            ctx.setBlendMode(.normal)
            ctx.addEllipse(in: ring)
            ctx.addEllipse(in: ring.insetBy(dx: 1.15, dy: 1.15))
            ctx.drawPath(using: .eoFill)
            ctx.addPath(CGPath(roundedRect: CGRect(x: -0.68, y: -0.45, width: 1.36, height: 3.3),
                               cornerWidth: 0.65, cornerHeight: 0.65, transform: nil))
            ctx.fillPath()
            ctx.fillEllipse(in: CGRect(x: -0.77, y: -2.82, width: 1.54, height: 1.54))
        } else if phase == .running && capture == .tun {
            let bolt = CGMutablePath()
            bolt.addLines(between: [.init(x: 1.9, y: 5), .init(x: -3.6, y: -0.55),
                                    .init(x: -0.6, y: -0.55), .init(x: -1.8, y: -5),
                                    .init(x: 3.6, y: 0.85), .init(x: 0.6, y: 0.85)])
            bolt.closeSubpath()
            ctx.setBlendMode(.clear)
            ctx.addPath(bolt)
            ctx.setLineWidth(2 * gap)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.setBlendMode(.normal)
            ctx.addPath(bolt)
            ctx.fillPath()
        }
    }
}
