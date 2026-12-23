import SwiftUI
import WaylineDomain

extension ServerRegion {
    var regionLabel: String {
        switch self {
        case .country(let code): Locale.current.localizedString(forRegionCode: code) ?? code
        case .local: String(localized: "局域网或本机")
        case .unknown: String(localized: "地区未知")
        }
    }

    // NSImage(named:) is shared with the large SwiftUI icons. Resize only a copy.
    @MainActor var menuImage: NSImage? {
        if case .country(let code) = self, let flag = ExitFlag.image(for: code)?.copy() as? NSImage {
            flag.size = NSSize(width: 15, height: 15)
            flag.accessibilityDescription = regionLabel
            return flag
        }
        return NSImage(systemSymbolName: self == .local ? "network" : "globe", accessibilityDescription: regionLabel)
    }
}

struct ServerRegionIcon: View {
    @Environment(\.wayline) private var theme
    let region: ServerRegion
    let size: CGFloat

    var body: some View {
        Group {
            if case .country(let code) = region, ExitFlag.image(for: code) != nil {
                ExitFlag(country: code, size: size)
            } else {
                Circle().fill(region == .local ? theme.colors.accent : theme.colors.muted.opacity(0.78))
                    .overlay {
                        if region == .local {
                            LocalNetworkGlyph().stroke(.white, style: StrokeStyle(lineWidth: max(1, size / 24),
                                lineCap: .round, lineJoin: .round)).padding(size * 0.21)
                        } else {
                            Image(systemName: "globe").resizable().scaledToFit().foregroundStyle(.white).padding(size * 0.16)
                        }
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore).accessibilityLabel(region.regionLabel).help(region.regionLabel)
    }
}

private struct LocalNetworkGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (x, y) in [(7, 0), (0, 14), (14, 14)] {
            path.addRoundedRect(in: CGRect(x: x, y: y, width: 6, height: 6),
                                cornerSize: CGSize(width: 1, height: 1))
        }
        path.move(to: CGPoint(x: 10, y: 6))
        path.addLine(to: CGPoint(x: 10, y: 10))
        path.move(to: CGPoint(x: 3, y: 14))
        path.addLine(to: CGPoint(x: 3, y: 10))
        path.addLine(to: CGPoint(x: 17, y: 10))
        path.addLine(to: CGPoint(x: 17, y: 14))
        return path.applying(CGAffineTransform(scaleX: rect.width / 20, y: rect.height / 20))
    }
}
