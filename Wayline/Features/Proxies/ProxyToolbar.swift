import SwiftUI
import WaylineDomain

struct ProxyToolbar: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel
    let compact: Bool
    let showExit: Bool

    var body: some View {
        HStack(spacing: compact ? theme.metrics.medium : theme.metrics.section) {
            theme.materials.divider.frame(width: 1, height: 22)
            HStack(spacing: theme.metrics.small) {
                Text("默认代理模式").foregroundStyle(theme.colors.muted)
                RoutingModeMenu(model: model)
            }.fixedSize()
            if showExit {
                GlobalExitMenu(model: model).frame(width: 200, alignment: .leading)
            }
        }.foregroundStyle(theme.colors.ink)
    }
}

struct RoutingModeMenu: View {
    @Environment(\.wayline) private var theme
    let model: OverviewModel

    var body: some View {
        WaylinePickerMenu(style: .compact) {
            ForEach(RoutingMode.allCases, id: \.self) { mode in
                Toggle(isOn: Binding(
                    get: { model.mode == mode },
                    set: { if $0 { model.mode = mode } }
                )) {
                    Text(verbatim: mode.localizedTitle)
                    description(for: mode)
                }
                .disabled(mode == .rule && model.profile.isEmpty)
            }
            Divider()
            Text("已启用的分流规则始终优先生效")
        } label: {
            Text(verbatim: model.mode.localizedTitle).font(theme.fonts.label)
        }
        .accessibilityLabel("默认代理模式")
        .accessibilityValue(model.mode.localizedTitle)
    }

    private func description(for mode: RoutingMode) -> Text {
        switch mode {
        case .rule: Text("按当前配置的规则分流")
        case .global: Text("使用指定的全局出口")
        case .direct: Text("直接连接目标地址")
        }
    }
}
