import SwiftUI
import WaylineDomain

struct ProxyToolbar: View {
    @Environment(\.wayline) private var theme
    @Bindable var model: OverviewModel
    let compact: Bool
    let showExit: Bool

    var body: some View {
        HStack(spacing: compact ? theme.metrics.medium : theme.metrics.section) {
            theme.materials.divider.frame(width: 1, height: 22)
            WaylineSegments(title: String(localized: "默认代理模式"), values: RoutingMode.allCases, selection: $model.mode,
                          disabledValue: model.profile.isEmpty ? .rule : nil, label: { $0.localizedTitle })
                .frame(width: compact ? 192 : 272)
            if showExit {
                GlobalExitMenu(model: model).frame(width: 200, alignment: .leading)
            }
        }.foregroundStyle(theme.colors.ink)
    }
}
