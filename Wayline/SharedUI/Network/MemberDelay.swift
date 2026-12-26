import SwiftUI
import WaylineDomain

struct MemberDelay: View {
    @Environment(\.wayline) private var theme
    let text: String
    let level: KernelSettings.SpeedTest.LatencyLevel?
    var compact = false
    var inline = false

    var body: some View {
        let color = theme.colors.latencyColor(level)
        let solid = level == .unavailable
        let plain = level == nil || (inline && !solid)
        let metrics = theme.metrics.badge[compact ? .compact : .regular]
        Text(verbatim: text)
            .font((compact ? theme.fonts.caption : theme.fonts.compactBody).weight(.semibold)).monospacedDigit()
            .foregroundStyle(solid ? Color.white : color)
            .padding(.horizontal, plain ? 0 : metrics.latencyInset)
            .frame(height: metrics.latencyHeight)
            .background(solid ? Color(nsColor: KernelSettings.SpeedTest.LatencyLevel.unavailable.menuFill)
                : color.opacity(plain ? 0 : theme.metrics.badge.fill), in: RoundedRectangle(cornerRadius: theme.metrics.iconRadius))
            .fixedSize()
    }
}
