import SwiftUI

/// The caller owns the draft, validation and submit behavior, including partial numeric input.
struct WaylineTextField: View {
    enum Kind {
        case text, number, multiline
        case secure(revealable: Bool)
    }

    private enum Editor { case plain, masked }
    @FocusState private var focused: Editor?
    @ViewState private var revealed = false
    let title: String
    @Binding var text: String
    var prompt: String?
    var kind: Kind = .text
    var size: WaylineFieldSize = .standard
    var invalid = false
    var autofocus = false

    private var activeEditor: Editor {
        if case .secure(let revealable) = kind, !revealable || !revealed { return .masked }
        return .plain
    }

    var body: some View {
        WaylineField(focused: focused != nil, size: size, invalid: invalid) {
            editor
                .accessibilityLabel(title)
                .accessibilityHint("输入有误", isEnabled: invalid)
            if case .secure(revealable: true) = kind {
                let action = (revealed ? String(localized: "隐藏") : String(localized: "显示")) + title
                Button(action, systemImage: revealed ? "eye.slash" : "eye") {
                    revealed.toggle()
                    focused = activeEditor
                }
                .buttonStyle(.waylineIcon).controlSize(.small).help(action)
            }
        }
        .onAppear { if autofocus { focused = activeEditor } }
    }

    @ViewBuilder private var editor: some View {
        let placeholder = prompt ?? title
        switch kind {
        case .secure where activeEditor == .masked:
            SecureField(placeholder, text: $text).focused($focused, equals: .masked)
        case .multiline:
            TextField(placeholder, text: $text, axis: .vertical)
                .lineLimit(2...6).padding(.vertical, 6)
                .focused($focused, equals: .plain)
        case .number:
            TextField(placeholder, text: $text)
                .monospacedDigit().multilineTextAlignment(.trailing)
                .focused($focused, equals: .plain)
        case .text, .secure:
            TextField(placeholder, text: $text).focused($focused, equals: .plain)
        }
    }
}
