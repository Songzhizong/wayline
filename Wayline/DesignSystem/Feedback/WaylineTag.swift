import SwiftUI

/// An attribute or classification, independent of health and selection.
struct WaylineTag: View {
    enum Kind { case neutral, highlighted }
    let title: String
    let kind: Kind
    let size: WaylineBadgeSize
    let inline: Bool

    init(_ title: String, kind: Kind = .neutral, size: WaylineBadgeSize = .compact, inline: Bool = false) {
        self.title = title
        self.kind = kind
        self.size = size
        self.inline = inline
    }

    var body: some View {
        WaylineStatusBadge(.init(title, kind == .highlighted ? .info : .neutral),
                           style: inline ? .text : .capsule, size: size)
    }
}
