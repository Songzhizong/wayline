import SwiftUI

private enum FilterSearchKey: LayoutValueKey {
    static let defaultValue = false
}

extension View {
    func waylineFilterSearch() -> some View { layoutValue(key: FilterSearchKey.self, value: true) }
}

struct WaylineFilterBar<Content: View>: View {
    @Environment(\.wayline) private var theme
    @ViewBuilder let content: () -> Content

    var body: some View {
        FilterLayout(gap: theme.metrics.small, minimum: theme.metrics.shortControlWidth) { content() }
    }
}

/// Reflow the same subviews so resizing never replaces a focused search field.
private struct FilterLayout: Layout {
    let gap, minimum: CGFloat

    struct Cache {
        let ideal: [CGSize]
        var result: (size: CGSize, frames: [CGRect])?
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(ideal: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    private func layout(_ proposal: ProposedViewSize, _ views: Subviews, cache: inout Cache) -> (CGSize, [CGRect]) {
        let ideal = cache.ideal
        let search = views.firstIndex { $0[FilterSearchKey.self] }
        let gaps = CGFloat(max(0, views.count - 1)) * gap
        let fixed = ideal.indices.filter { $0 != search }.reduce(gaps) { $0 + ideal[$1].width }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? (fixed + minimum)
        if let result = cache.result, result.size.width == width { return result }
        let separate = fixed + minimum > width
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0
        var start = 0
        func finishRow() {
            for i in start..<frames.count { frames[i].origin.y += (height - frames[i].height) / 2 }
            start = frames.count
            y += height + gap
            x = 0
            height = 0
        }
        for i in views.indices {
            let slot = i == search ? (separate ? width : width - fixed) : min(width, ideal[i].width)
            if x > 0 && x + slot > width + 0.5 { finishRow() }
            let size = views[i].sizeThatFits(.init(width: slot, height: nil))
            let leading = i == search && i > 0 ? max(0, slot - size.width) : 0
            frames.append(CGRect(origin: CGPoint(x: x + leading, y: y), size: size))
            height = max(height, size.height)
            x += slot + gap
        }
        finishRow()
        let result = (CGSize(width: width, height: y - gap), frames)
        cache.result = result
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        layout(proposal, subviews, cache: &cache).0
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        for (i, frame) in layout(.init(bounds.size), subviews, cache: &cache).1.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                              proposal: .init(frame.size))
        }
    }
}

struct WaylineClearFilters: View {
    var help: LocalizedStringKey = "清除搜索和筛选"
    let reset: () -> Void

    var body: some View {
        Button("清除筛选", systemImage: "xmark.circle", action: reset)
            .buttonStyle(.waylineIcon).controlSize(.regular).help(help)
    }
}
