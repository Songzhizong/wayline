import SwiftUI

struct WaylineSettingsRow<Control: View>: View {
    enum Width { case automatic, short, standard, wide, flexible }

    @Environment(\.wayline) private var theme
    let title: String
    var symbol: String?
    var detail: String?
    var width: Width = .automatic
    @ViewBuilder var control: () -> Control

    private var controlWidth: CGFloat? {
        switch width {
        case .automatic: nil
        case .short: theme.metrics.shortControlWidth
        case .standard: theme.metrics.standardControlWidth
        case .wide: theme.metrics.wideControlWidth
        case .flexible: .infinity
        }
    }

    var body: some View {
        let metrics = theme.metrics
        SettingsLayout(width: controlWidth, gap: metrics.large, lineGap: metrics.small,
                       labelLimit: metrics.standardControlWidth) {
            HStack(spacing: metrics.small) {
                if let symbol {
                    Image(systemName: symbol).font(theme.fonts.settingSymbol).foregroundStyle(theme.colors.accent)
                        .frame(width: 22).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: metrics.settingDetailGap) {
                    Text(title).font(theme.fonts.compactBody)
                    if let detail {
                        Text(detail).font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: metrics.small) { control() }
                .labelsHidden().font(theme.fonts.input)
        }
        .padding(.vertical, metrics.small)
        .frame(minHeight: detail == nil ? metrics.list.comfortable : metrics.list.detailed)
    }
}

// Keep the same controls mounted when resizing, including the field that owns focus.
private struct SettingsLayout: Layout {
    let width: CGFloat?
    let gap, lineGap, labelLimit: CGFloat

    private func measure(_ proposal: ProposedViewSize, _ views: Subviews) -> (size: CGSize, text: CGSize, control: CGSize, stacked: Bool) {
        let label = views[0].sizeThatFits(.unspecified)
        let ideal = views[1].sizeThatFits(.unspecified)
        let preferred = width == .infinity ? labelLimit : width ?? ideal.width
        let available = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? (label.width + gap + preferred)
        let reserved = min(labelLimit, label.width)
        let stacked = reserved + gap + preferred > available
        let limit = stacked ? available : available - reserved - gap
        let control = views[1].sizeThatFits(.init(width: min(width ?? ideal.width, limit), height: nil))
        let textWidth = stacked ? available : max(0, available - gap - control.width)
        let text = views[0].sizeThatFits(.init(width: textWidth, height: nil))
        let height = stacked ? text.height + lineGap + control.height : max(text.height, control.height)
        return (CGSize(width: available, height: height), text, control, stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(proposal, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (_, text, control, stacked) = measure(.init(bounds.size), subviews)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: stacked ? bounds.minY : bounds.midY - text.height / 2),
                          proposal: .init(text))
        subviews[1].place(at: CGPoint(x: bounds.maxX - control.width,
                                      y: stacked ? bounds.maxY - control.height : bounds.midY - control.height / 2),
                          proposal: .init(control))
    }
}
