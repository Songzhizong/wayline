import SwiftUI
import WaylineDomain

struct PersonalGroupIcon: View {
    let mode: ProxyGroup.Mode

    private var color: Color {
        switch mode {
        case .automatic: .purple
        case .select: .blue
        case .fallback: .teal
        case .balance: .indigo
        }
    }

    var body: some View {
        Image(systemName: "square.3.layers.3d")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(color).frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }
}
