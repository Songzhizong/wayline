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

    @MainActor private static let localImage = artwork("RegionLocal", fallback: "network")
    @MainActor private static let unknownImage = artwork("RegionUnknown", fallback: "globe")

    @MainActor private static func artwork(_ name: String, fallback: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "svg").flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
    }

    @MainActor var regionImage: NSImage? {
        switch self {
        case .country(let code): ExitFlag.image(for: code) ?? Self.unknownImage
        case .local: Self.localImage
        case .unknown: Self.unknownImage
        }
    }

    // Resize only the menu copy. SwiftUI shares the original artwork across sizes.
    @MainActor var menuImage: NSImage? {
        guard let image = regionImage?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: 15, height: 15)
        image.accessibilityDescription = regionLabel
        return image
    }
}

struct ServerRegionIcon: View {
    let region: ServerRegion
    let size: CGFloat

    var body: some View {
        Group {
            if case .country(let code) = region {
                ExitFlag(country: code, size: size)
            } else if let image = region.regionImage {
                Image(nsImage: image).renderingMode(.original).resizable()
                    .interpolation(.high).scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore).accessibilityLabel(region.regionLabel).help(region.regionLabel)
    }
}
