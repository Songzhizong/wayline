import SwiftUI

/// Equal-width, single-selection tabs. The binding remains the source of truth.
struct WaylineSegments<Value: Hashable, Content: View>: View {
    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var controlSize
    @FocusState private var focusedIndex: Int?

    let title: String
    let values: [Value]
    @Binding var selection: Value
    var disabledValue: Value?
    var shortcut: ((Value) -> KeyboardShortcut)?
    var subdued = false
    let label: (Value) -> String
    @ViewBuilder let content: (Value) -> Content

    private var compact: Bool { controlSize == .small || controlSize == .mini }
    private var height: CGFloat {
        if compact { return 28 }
        return controlSize == .large ? theme.metrics.fieldHeight : theme.metrics.secondaryHeight
    }

    private struct Slider<BodyContent: View>: View, Animatable {
        nonisolated var position: CGFloat
        let content: (CGFloat) -> BodyContent

        nonisolated var animatableData: CGFloat {
            get { position }
            set { position = newValue }
        }

        var body: some View { content(position) }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { index in
                let value = values[index]
                Button {
                    if selection != value { selection = value }
                } label: {
                    // Reserve the intrinsic height of custom labels, including two-line summaries.
                    item(value).hidden()
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: height - 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled(value))
                .focused($focusedIndex, equals: index)
                .keyboardShortcut(shortcut?(value))
                .accessibilityLabel(label(value)).accessibilityAddTraits(value == selection ? .isSelected : [])
                .help(label(value))
            }
        }
        .background {
            GeometryReader { geometry in
                if let index = values.firstIndex(of: selection) {
                    if let animation = theme.materials.animation {
                        KeyframeAnimator(initialValue: CGFloat.zero, trigger: index) { stretch in
                            Slider(position: CGFloat(index)) { position in
                                segments(at: position, stretch: stretch, in: geometry.size)
                            }
                            .animation(animation, value: index)
                        } keyframes: { _ in
                            CubicKeyframe(0.14, duration: 0.08)
                            CubicKeyframe(0, duration: 0.08)
                        }
                    } else {
                        segments(at: CGFloat(index), stretch: 0, in: geometry.size)
                    }
                } else {
                    labels(theme.colors.ink)
                }
            }
            .accessibilityHidden(true)
        }
        .padding(3)
        .opacity(enabled ? 1 : 0.5)
        .modifier(SegmentSurface(subdued: subdued))
        .accessibilityElement(children: .contain).accessibilityLabel(title)
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
    }

    private func isDisabled(_ value: Value) -> Bool {
        disabledValue.map { $0 == value } ?? false
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard enabled, let focusedIndex else { return .ignored }
        var next = focusedIndex + delta
        while values.indices.contains(next) {
            let value = values[next]
            if !isDisabled(value) {
                selection = value
                self.focusedIndex = next
                return .handled
            }
            next += delta
        }
        return .ignored
    }

    private func item(_ value: Value) -> some View {
        content(value)
            .font(compact ? theme.fonts.compactBody.weight(.medium) : theme.fonts.button)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 3)
    }

    private func segments(at position: CGFloat, stretch: CGFloat, in size: CGSize) -> some View {
        let step = size.width / CGFloat(values.count)
        let left = step * position
        let extra = max(0, min(step * stretch / 2, left, size.width - left - step))
        let rect = CGRect(x: left - extra, y: 0, width: step + 2 * extra, height: size.height)
        let shape = RoundedRectangle(cornerRadius: theme.metrics.iconRadius)
        // Cut both label colors along the same moving edge, including during a reversal.
        let inside = shape.path(in: rect)
        let outside = Path { path in
            path.addRect(CGRect(origin: .zero, size: size))
            path.addPath(inside)
        }

        return ZStack(alignment: .topLeading) {
            labels(theme.colors.ink, position: position)
                .clipShape(outside, style: FillStyle(eoFill: true))
            Group {
                if subdued {
                shape.fill(theme.colors.accent.opacity(0.13))
            } else if #available(macOS 26.0, *), theme.materials.usesBackdrop {
                    Color.clear.glassEffect(.regular.tint(theme.colors.action)
                        .interactive(theme.materials.animation != nil), in: shape)
                } else {
                    shape.fill(theme.colors.action)
                }
            }
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX)
            labels(subdued ? theme.colors.accent : .white).clipShape(inside)
        }
        .transaction { $0.animation = nil }
    }

    private func labels(_ color: Color, position: CGFloat? = nil) -> some View {
        HStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { index in
                let value = values[index]
                item(value)
                    .foregroundStyle(color)
                    .opacity(isDisabled(value) ? 0.45 : 1)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .leading) {
                        if !subdued, index > 0, let position {
                            let distance = abs(CGFloat(index) - 0.5 - position)
                            theme.materials.divider.frame(width: 1, height: 16)
                                .opacity(min(1, max(0, distance - 0.5)))
                        }
                    }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct SegmentSurface: ViewModifier {
    let subdued: Bool
    func body(content: Content) -> some View {
        if subdued { content } else { content.waylineControlSurface() }
    }
}

extension WaylineSegments where Content == Text {
    init(title: String, values: [Value], selection: Binding<Value>, disabledValue: Value? = nil,
         subdued: Bool = false, label: @escaping (Value) -> String) {
        self.init(title: title, values: values, selection: selection, disabledValue: disabledValue,
                  subdued: subdued, label: label) { Text(verbatim: label($0)) }
    }
}
