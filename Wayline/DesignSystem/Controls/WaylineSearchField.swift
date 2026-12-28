import SwiftUI

/// Shared search appearance. The caller owns filtering, shortcuts and result selection.
struct WaylineSearchField: View {
    struct ResultNavigation {
        let focusRequest: Int
        let move: (Int) -> Void
        let submit: () -> Void
        var reopen: (() -> Void)?
        var dismiss: (() -> Void)?
    }

    @FocusState private var localFocus: Bool
    @ViewState private var editorFocused = false

    let title: String
    @Binding var query: String
    var label: String?
    var size: WaylineFieldSize = .standard
    var focus: FocusState<Bool>.Binding?
    var autofocus = false
    var navigation: ResultNavigation?

    var body: some View {
        let target = focus ?? $localFocus
        let focused = navigation == nil ? target.wrappedValue : editorFocused
        WaylineFormField(title: label) {
            WaylineField(symbol: "magnifyingglass", focused: focused, size: size) {
                if let navigation {
                    SearchResultEditor(title: title, query: $query, focused: $editorFocused, navigation: navigation)
                        .frame(maxWidth: .infinity)
                } else {
                    TextField(title, text: $query)
                        .focused(target)
                        .accessibilityLabel(label ?? title)
                        .onAppear { if autofocus { target.wrappedValue = true } }
                }
                if !query.isEmpty {
                    let action = String(localized: "清除搜索")
                    Button(action, systemImage: "xmark.circle.fill") {
                        query = ""
                    }
                    .buttonStyle(.plain).labelStyle(.iconOnly)
                    .foregroundStyle(.secondary).help(action)
                }
            }
        }
    }
}

// Use a borderless native editor when the results need arrow keys and IME-aware commands.
// The surrounding WaylineSearchField provides the icon, focus ring and clear action.
struct SearchResultEditor: NSViewRepresentable {
    @Environment(\.wayline) private var theme
    let title: String
    @Binding var query: String
    @Binding var focused: Bool
    let navigation: WaylineSearchField.ResultNavigation
    var skipInitialFocus = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.skipInitialFocus = skipInitialFocus
        field.reopen = navigation.reopen
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.font = .systemFont(ofSize: theme.fonts.inputSize)
        field.placeholderString = title
        field.setAccessibilityLabel(title)
        field.setAccessibilitySubrole(.searchField)
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let delegate = context.coordinator
        let select = delegate.parent.navigation.focusRequest != navigation.focusRequest
        delegate.parent = self
        field.reopen = navigation.reopen
        field.onFocus = { delegate.parent.focused = true }
        if field.stringValue != query, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = query
        }
        if select {
            DispatchQueue.main.async { [weak field] in field?.selectText(nil) }
        }
    }

    final class Field: NSTextField {
        // Leave initial focus on the sidebar list. Once visible the field participates in Tab navigation.
        var skipInitialFocus = false
        override var canBecomeKeyView: Bool {
            (!skipInitialFocus || window?.isVisible == true) && super.canBecomeKeyView
        }

        var reopen: (() -> Void)?
        var onFocus: (() -> Void)?

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { onFocus?() }
            return accepted
        }

        // AppKit can hand focus directly to the window's field editor.
        override func selectText(_ sender: Any?) {
            super.selectText(sender)
            if currentEditor() != nil { onFocus?() }
        }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            if currentEditor() != nil { onFocus?() }
        }

        private var clickMonitor: Any?

        // Clicks within the active field editor bypass NSTextField.mouseDown.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
            guard window != nil, reopen != nil else { return }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                if let self, event.window === self.window,
                   self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.reopen?()
                }
                return event
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchResultEditor
        init(_ parent: SearchResultEditor) { self.parent = parent }

        func controlTextDidEndEditing(_ notification: Notification) {
            parent.focused = false
            parent.navigation.dismiss?()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? Field,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            parent.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.cancelOperation(_:)):
                parent.query = ""
                control.window?.makeFirstResponder(nil)
            case #selector(NSResponder.insertNewline(_:)): parent.navigation.submit()
            case #selector(NSResponder.moveUp(_:)): parent.navigation.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.navigation.move(1)
            default: return false
            }
            return true
        }
    }
}
