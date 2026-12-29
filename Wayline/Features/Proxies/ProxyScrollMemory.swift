import SwiftUI

// Each segment retains only its last sidebar and detail viewport. Scrolling
// should not invalidate the entire proxy page on every geometry change.
@MainActor final class ProxyScrollOffsets {
    var sidebar: (key: String, y: CGFloat)?
    var detail: (key: String, y: CGFloat)?
}

struct ProxyScrollMemory: ViewModifier {
    let offsets: ProxyScrollOffsets?
    let key: String
    var sidebar = false
    @ViewState private var position = ScrollPosition()
    @ViewState private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content.scrollPosition($position)
            .task {
                let saved = sidebar ? offsets?.sidebar : offsets?.detail
                if let saved, saved.key == key { position.scrollTo(y: saved.y) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                offset = max(0, y)
            }
            .onDisappear {
                if sidebar { offsets?.sidebar = (key, offset) }
                else { offsets?.detail = (key, offset) }
            }
    }
}
