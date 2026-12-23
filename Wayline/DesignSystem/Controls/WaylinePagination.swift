import SwiftUI

struct WaylinePageRange: Equatable {
    let index, last: Int
    let range: Range<Int>
    let count: Int

    init(count: Int, size: Int, index: Int) {
        precondition(size > 0 && count >= 0)
        self.count = count
        last = max(0, count - 1) / size
        self.index = min(last, max(0, index))
        let start = self.index * size
        range = start..<(start + min(size, count - start))
    }

    var summary: String {
        range.isEmpty ? "0 / 0" : "\(range.lowerBound + 1)–\(range.upperBound) / \(count)"
    }
}

struct WaylinePagination: View {
    @Environment(\.wayline) private var theme
    private let title: String
    private let previous, next: (() -> Void)?
    private let history: Bool

    init(_ page: WaylinePageRange, change: @escaping (Int) -> Void) {
        title = page.summary
        previous = page.index > 0 ? { change(page.index - 1) } : nil
        next = page.index < page.last ? { change(page.index + 1) } : nil
        history = false
    }

    init(historyPage: Int, newer: (() -> Void)?, older: (() -> Void)?) {
        title = String(localized: "第 \(historyPage) 页")
        previous = newer
        next = older
        history = true
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(compact: false).fixedSize()
            controls(compact: true)
        }.controlSize(.small).font(theme.fonts.compactBody)
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: theme.metrics.small) {
            action(history ? String(localized: "较新") : String(localized: "上一页"), "chevron.left", previous, compact)
            Text(title).monospacedDigit().foregroundStyle(theme.colors.muted).lineLimit(1)
            action(history ? String(localized: "更早") : String(localized: "下一页"), "chevron.right", next, compact)
        }
    }

    @ViewBuilder private func action(_ name: String, _ icon: String, _ perform: (() -> Void)?, _ compact: Bool) -> some View {
        let button = Button(name, systemImage: icon) { perform?() }.disabled(perform == nil)
        if compact { button.buttonStyle(.waylineIcon).help(name) }
        else { button.buttonStyle(.waylineSecondary) }
    }
}
