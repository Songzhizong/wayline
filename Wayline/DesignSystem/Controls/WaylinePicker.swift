import SwiftUI

enum WaylinePickerStyle { case standard, compact, inline }

/// The trigger is shared by native menus and searchable popovers.
struct WaylinePickerLabel<Content: View>: View {
    @Environment(\.wayline) private var theme
    var style: WaylinePickerStyle = .standard
    var fillsWidth = false
    var showsIndicator = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: theme.metrics.small) {
            content()
            if fillsWidth { Spacer(minLength: 0) }
            if showsIndicator {
                Image(systemName: "chevron.down")
                    .font(theme.fonts.caption.weight(.semibold))
                    .fixedSize().accessibilityHidden(true)
            }
        }
        .lineLimit(1).truncationMode(.middle)
        .font(theme.fonts.input)
        .padding(.horizontal, style == .inline ? 0 : theme.metrics.medium)
        .frame(minHeight: style == .inline ? 28 : style == .compact ? theme.metrics.secondaryHeight : theme.metrics.fieldHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct WaylinePickerButtonStyle: ButtonStyle {
    @Environment(\.wayline) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovered = false
    let style: WaylinePickerStyle

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.buttonRadius)
        let accent = theme.colors.accent
        configuration.label
            .background {
                if style != .inline {
                    shape.fill(theme.materials.control).strokeBorder(theme.materials.controlBorder)
                }
            }
            .overlay {
                shape.fill(accent.opacity(!enabled ? 0 : configuration.isPressed ? 0.14 : hovered ? 0.09 : 0))
                    .allowsHitTesting(false)
            }
            .overlay {
                if focused && enabled {
                    shape.stroke(accent).allowsHitTesting(false)
                    shape.inset(by: -1.5).stroke(accent.opacity(0.32), lineWidth: 3).allowsHitTesting(false)
                }
            }
            .opacity(enabled ? 1 : theme.increasedContrast ? 0.65 : 0.48)
            .onHover { hovered = $0 }
    }
}

/// Also supports composite labels and menus containing multiple independent choices.
struct WaylinePickerMenu<Options: View, Label: View>: View {
    var style: WaylinePickerStyle = .standard
    var fillsWidth = false
    @ViewBuilder let options: () -> Options
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu(content: options) {
            WaylinePickerLabel(style: style, fillsWidth: fillsWidth, content: label)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(WaylinePickerButtonStyle(style: style))
    }
}

/// Render a single list directly in the native menu. Values may be optional or unavailable.
struct WaylinePicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [(Value, String)]
    var style: WaylinePickerStyle = .standard
    var fillsWidth = true
    var showsTitle = false
    var placeholder = String(localized: "请选择")

    var body: some View {
        let current = choices.first { $0.0 == selection }?.1 ?? placeholder
        WaylineFormField(title: showsTitle ? title : nil, inline: true) {
            WaylinePickerMenu(style: style, fillsWidth: fillsWidth) {
                Picker(title, selection: $selection) {
                    ForEach(choices, id: \.0) { value, name in
                        Text(verbatim: name).tag(value)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                Text(verbatim: current)
            }
            .disabled(choices.isEmpty)
            .accessibilityLabel(title).accessibilityValue(current).help(current)
        }
    }
}
