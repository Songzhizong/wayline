import SwiftUI

/// The caller keeps the native editor, including its selection and keyboard handling.
struct WaylineEditor<Editor: View>: View {
    @Environment(\.wayline) private var theme
    let title: String
    let focused: Bool
    var invalid = false
    var monospaced = false
    var placeholder = ""
    @ViewBuilder let editor: () -> Editor

    var body: some View {
        WaylineField(focused: focused, invalid: invalid) {
            editor()
                .font(monospaced ? theme.fonts.body.monospaced() : theme.fonts.input)
                .autocorrectionDisabled()
                .scrollContentBackground(.hidden)
                .padding(.horizontal, -5)
                .overlay(alignment: .topLeading) {
                    if !placeholder.isEmpty {
                        Text(placeholder).foregroundStyle(theme.colors.muted)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(.vertical, theme.metrics.small)
                .accessibilityLabel(title)
        }
    }
}

struct WaylineCodeEditor: View {
    let title: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        WaylineEditor(title: title, focused: focused, monospaced: true) {
            TextEditor(text: $text).focused($focused)
        }
    }
}
