import SwiftUI

enum RuleEditorField: String {
    case apps = "应用程序", hosts = "目标地址", ports = "目标端口"

    var symbol: String {
        switch self {
        case .apps: "macwindow"
        case .hosts: "globe"
        case .ports: "point.3.connected.trianglepath.dotted"
        }
    }
}

struct RuleFieldLabel: View {
    @Environment(\.wayline) private var theme
    let field: RuleEditorField
    let include: Binding<Bool>?

    var body: some View {
        HStack(spacing: 8) {
            if let include {
                Toggle(field.localizedTitle, isOn: include).waylineCheckbox()
            } else {
                Image(systemName: field.symbol).foregroundStyle(theme.colors.accent)
                    .font(theme.fonts.rowIcon).frame(width: 24).accessibilityHidden(true)
                Text(field.localizedTitle)
            }
        }.font(theme.fonts.label).fixedSize()
    }
}

struct RuleTextField: View {
    @Environment(\.wayline) private var theme
    @FocusState private var localFocus: RuleEditorField?
    let title: String
    let hint: String
    @Binding var text: String
    var field: RuleEditorField = .apps
    var focus: FocusState<RuleEditorField?>.Binding?
    var invalid = false

    var body: some View {
        let binding = focus ?? $localFocus
        WaylineEditor(title: title, focused: binding.wrappedValue == field, invalid: invalid,
                      placeholder: text.isEmpty ? hint : "") {
            TextEditor(text: $text).focused(binding, equals: field)
        }
    }
}

struct RuleFeedback: View {
    @Environment(\.wayline) private var theme
    let report: RuleInputReport

    var body: some View {
        Text(verbatim: report.issue ?? report.summary)
            .font(theme.fonts.compactBody)
            .foregroundStyle(report.issue == nil ? theme.colors.muted : theme.colors.error)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct RuleRecognitionList: View {
    let items: [String]

    var body: some View {
        WaylineScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(items.indices, id: \.self) { index in
                    Text(verbatim: items[index]).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.frame(width: 400, height: min(280, CGFloat(items.count) * 30 + 8))
    }
}

/// NSTextView consumes Tab as text and some app commands before SwiftUI can move focus.
/// Only route editor navigation inside the active sheet. Leave marked text to the IME.
struct RuleEditorKeys: NSViewRepresentable {
    let focus: (RuleEditorField) -> Bool

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.focus = focus }

    final class Anchor: NSView {
        var focus: ((RuleEditorField) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, window.isKeyWindow, event.window === window,
                      (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
                if modifiers == .command {
                    switch event.charactersIgnoringModifiers {
                    case "1" where focus?(.apps) == true: return nil
                    case "2" where focus?(.hosts) == true: return nil
                    case "3" where focus?(.ports) == true: return nil
                    default: return event
                    }
                }
                if event.keyCode == 48, let text = window.firstResponder as? NSTextView, !text.isFieldEditor {
                    if modifiers.isEmpty { window.selectNextKeyView(nil); return nil }
                    if modifiers == .shift { window.selectPreviousKeyView(nil); return nil }
                }
                return event
            }
        }
    }
}
