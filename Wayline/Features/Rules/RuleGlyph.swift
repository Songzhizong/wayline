import SwiftUI
import WaylineDomain

enum RuleGlyph: Equatable {
    case application(String), process, domain, network, port, reject

    init(_ rule: PersonalRule) {
        // Rejection is a destination and can accompany any combination of conditions.
        if rule.exit == .reject {
            self = .reject
        } else if let app = rule.applications.first {
            switch app {
            case .bundle(let path), .executable(let path): self = .application(path)
            case .name, .namePattern, .pathPattern: self = .process
            }
        } else if let address = rule.addresses.first {
            self = address.contains("/") || ServerRegion.isIP(address) ? .network : .domain
        } else {
            self = .port
        }
    }

    @MainActor private static func image(_ name: String, fallback: String) -> Image {
        if let url = Bundle.main.url(forResource: name, withExtension: "svg"),
           let image = NSImage(contentsOf: url) {
            return Image(nsImage: image)
        }
        return Image(systemName: fallback)
    }

    @MainActor private static let link = image("RuleDomain", fallback: "link")
    @MainActor private static let earth = image("RuleNetwork", fallback: "globe")
    @MainActor private static let socket = image("RulePort", fallback: "cable.connector")
    @MainActor private static let stop = image("RuleReject", fallback: "minus.circle.fill")

    @MainActor private var artwork: Image {
        switch self {
        case .domain: Self.link
        case .network: Self.earth
        case .port: Self.socket
        case .reject: Self.stop
        case .application: ProcessArtwork.application
        case .process: ProcessArtwork.terminal
        }
    }

    @MainActor @ViewBuilder func icon(size: CGFloat) -> some View {
        if case .application(let path) = self {
            ApplicationIcon(path: path, size: size)
        } else {
            artwork.renderingMode(.original).resizable().scaledToFit()
                .frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}

struct ApplicationIcon: View {
    let path: String
    let size: CGFloat
    @ViewState private var icon: ApplicationIconArtwork?

    var body: some View {
        Group {
            if let icon { icon.view(size: size) }
            else { ProcessArtwork.application }
        }
        .frame(width: size, height: size)
        .onChange(of: path, initial: true) { _, path in
            icon = ApplicationIconArtwork(NSWorkspace.shared.icon(forFile: path))
        }
        .accessibilityHidden(true)
    }
}
