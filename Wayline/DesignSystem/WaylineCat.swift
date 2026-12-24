import CoreGraphics

/// V2 artwork. Local coordinates are in points, origin at the head's centre, positive Y up.
enum WaylineCat {
    enum Eyes { case open, blinking, closed }
    static let orange = CGColor(srgbRed: 1, green: 0.36, blue: 0, alpha: 1)
    static let blue = CGColor(srgbRed: 0.025, green: 0.42, blue: 0.98, alpha: 1)

    static func draw(in context: CGContext, center: CGPoint, height: CGFloat,
                     color: CGColor, eyes: Eyes = .open) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: height / 100, y: height / 100)
        let path = CGMutablePath()
        // Mirror one continuous contour so no seam appears at small sizes.
        let curves: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (70,15, 76,15.5, 82,16.7), (84,17, 85,16.8, 86,16),
            (93,10, 101,3, 106,1), (111,-1.5, 114.6,0.5, 116.5,5),
            (119.5,13, 120,27, 120,35), (124,42, 127,50, 127,59),
            (127,84, 102,100, 63.5,100)
        ]
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x - 63.5, y: 50 - y) }
        path.move(to: point(63.5, 15))
        for (a,b,c,d,x,y) in curves {
            path.addCurve(to: point(x,y), control1: point(a,b), control2: point(c,d))
        }
        for i in curves.indices.reversed() {
            let (a,b,c,d,_,_) = curves[i]
            let end = i == 0 ? point(63.5,15) : point(127 - curves[i-1].4, curves[i-1].5)
            path.addCurve(to: end, control1: point(127-c,d), control2: point(127-a,b))
        }
        path.closeSubpath()
        let size: CGSize = switch eyes {
        case .open: CGSize(width: 13.33, height: 13.33)
        case .blinking: CGSize(width: 15.67, height: 9.67)
        case .closed: CGSize(width: 21.33, height: 7)
        }
        for x: CGFloat in [-25, 25] {
            let rect = CGRect(origin: CGPoint(x: x - size.width/2, y: -5.67 - size.height/2), size: size)
            path.addRoundedRect(in: rect, cornerWidth: size.height/2, cornerHeight: size.height/2)
        }
        context.setFillColor(color)
        context.addPath(path)
        context.drawPath(using: .eoFill)
    }

    // Shared 22 × 22 pt artwork. Dock rendering scales the same silhouette.
    static func drawEngineer(in context: CGContext, color: CGColor, alpha: CGFloat = 1, eyes: Eyes = .open) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }
        draw(in: context, center: CGPoint(x: 11, y: 10.5), height: 15, color: color, eyes: eyes)

        let helmet = CGMutablePath()
        helmet.addArc(center: CGPoint(x: 11, y: 12), radius: 7.5, startAngle: 0, endAngle: .pi, clockwise: false)
        helmet.closeSubpath()
        helmet.addRoundedRect(in: CGRect(x: 0, y: 12, width: 22, height: 2), cornerWidth: 1, cornerHeight: 1)
        context.setBlendMode(.clear)
        context.setLineWidth(2)
        context.addPath(helmet)
        context.drawPath(using: .fillStroke)
        context.setBlendMode(.normal)
        context.setFillColor(color)
        context.addPath(helmet)
        context.fillPath()
        context.setBlendMode(.clear)
        for x: CGFloat in [8, 13] {
            context.addPath(CGPath(roundedRect: CGRect(x: x, y: 14.5, width: 1, height: 3.5),
                                   cornerWidth: 0.5, cornerHeight: 0.5, transform: nil))
        }
        context.fillPath()
    }
}
