import SwiftUI

extension ButtonStyle where Self == WaylineButtonStyle {
    static var waylinePrimary: Self { .init(kind: .primary) }
    static var waylineDanger: Self { .init(kind: .danger) }
    static var waylineSecondary: Self { .init(kind: .secondary) }
    static var waylineGhost: Self { .init(kind: .ghost) }
    static var waylineIcon: Self { .init(kind: .icon) }
}

private enum WaylineButtonBusyKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var waylineButtonBusy: Bool {
        get { self[WaylineButtonBusyKey.self] }
        set { self[WaylineButtonBusyKey.self] = newValue }
    }
}

extension View {
    /// Use after buttonStyle. Keep the original label in the layout while work is in flight.
    func waylineLoading(_ busy: Bool) -> some View {
        environment(\.waylineButtonBusy, busy)
            .disabled(busy)
            .accessibilityValue("处理中", isEnabled: busy)
    }
}

private struct ButtonLabel: LabelStyle {
    let metrics: WaylineTheme.ButtonMetrics

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: metrics.gap) {
            configuration.icon.font(.system(size: metrics.symbol))
            configuration.title
        }
    }
}

struct WaylineButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger, ghost, icon }
    let kind: Kind
    @Environment(\.wayline) private var theme
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.waylineButtonBusy) private var busy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let c = theme.colors
        let metrics = theme.metrics.button(size, fonts: theme.fonts)
        let prominent = kind == .primary || kind == .danger
        let shape = RoundedRectangle(cornerRadius: metrics.radius)
        let destructive = configuration.role == .destructive || kind == .danger
        let highlight = destructive ? c.error : c.accent
        let pressed = configuration.isPressed
        let active = enabled && (hovered || pressed)
        let feedback: Animation? = reduceMotion ? nil : .easeOut(duration: 0.12)
        let foreground = prominent ? Color.white : kind == .ghost ? c.accent : c.ink
        return Group {
            if kind == .icon {
                configuration.label.labelStyle(.iconOnly)
                    .font(.system(size: metrics.symbol, weight: .medium))
                    .foregroundStyle(destructive && active ? c.error : c.ink)
                    .frame(width: metrics.height, height: metrics.height)
            } else {
                configuration.label.labelStyle(ButtonLabel(metrics: metrics))
                    .font(metrics.font).lineLimit(1)
                    .foregroundStyle(destructive && !prominent ? c.error : foreground)
                    .padding(.horizontal, kind == .ghost ? metrics.ghostInset : metrics.inset)
                    .frame(minWidth: kind == .ghost ? nil : metrics.height, minHeight: metrics.height)
            }
        }
        .opacity(busy ? 0 : 1)
        .background {
            if prominent {
                shape.fill(kind == .danger ? c.error : c.action)
            } else if kind == .secondary {
                shape.fill(theme.materials.control).strokeBorder(theme.materials.controlBorder)
            } else if kind == .ghost {
                let opacity = !active ? 0.0 : pressed ? 0.14 : 0.08
                shape.fill(highlight.opacity(opacity))
                    .animation(feedback, value: pressed)
            }
        }
        .overlay {
            if kind != .ghost {
                shape.fill((pressed ? Color.black : highlight)
                    .opacity(!active ? 0 : pressed ? 0.14 : 0.09))
                    .allowsHitTesting(false)
            }
            if focused && enabled {
                shape.stroke(c.accent, lineWidth: theme.increasedContrast ? 2 : 1).allowsHitTesting(false)
                shape.inset(by: -1.5).stroke(c.accent.opacity(0.32), lineWidth: 3).allowsHitTesting(false)
            }
            if busy {
                ProgressView().controlSize(.small).tint(foreground)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .contentShape(shape)
        .compositingGroup()
        .opacity(enabled || busy ? 1 : theme.increasedContrast ? 0.65 : prominent ? 0.34 : 0.48)
        .onHover { hovered = $0 }
        .animation(feedback, value: hovered)
    }
}
