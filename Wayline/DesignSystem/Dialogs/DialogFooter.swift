import SwiftUI

enum DialogShortcut {
    case submit, save, submitAndSave
}

/// Only the primary action owns submission shortcuts. Destructive actions never own one.
struct DialogActions: View {
    @Environment(\.wayline) private var theme
    var busy = false
    var destructive = false
    var enabled = true
    var shortcut: DialogShortcut = .submit
    var cancelTitle: String? = String(localized: "取消")
    var cancel: (() -> Void)?
    let primary: String?
    let submit: () -> Void

    var body: some View {
        HStack(spacing: theme.metrics.medium) {
            if let cancel, let cancelTitle {
                Button(action: cancel) { Text(cancelTitle).frame(minWidth: 52) }
                    .buttonStyle(.waylineSecondary).keyboardShortcut(.cancelAction)
            }
            if let primary {
                Button(role: destructive ? .destructive : nil, action: submit) {
                    Text(primary).frame(minWidth: 52)
                }
                    .buttonStyle(destructive ? WaylineButtonStyle.waylineDanger : .waylinePrimary)
                    .waylineLoading(busy)
                    .keyboardShortcut(destructive ? nil : shortcut == .save ? KeyboardShortcut("s") : .defaultAction)
                    .background {
                        if !destructive && shortcut == .submitAndSave {
                            Button(primary, action: submit).keyboardShortcut("s")
                                .hidden().allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .disabled(!enabled)
            }
        }
        .controlSize(.large)
        .disabled(busy)
    }
}

struct DialogFooter<Actions: View>: View {
    @Environment(\.wayline) private var theme
    var accessory: AnyView?
    var error: String?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: theme.metrics.medium) {
            accessory?.padding(.horizontal, theme.metrics.section)
            if let error {
                // Keep the actions reachable even with a very long diagnostic.
                ViewThatFits(in: .vertical) {
                    WaylineNotice(error, kind: .error).padding(.horizontal, theme.metrics.section)
                        .fixedSize(horizontal: false, vertical: true)
                    WaylineScrollView { WaylineNotice(error, kind: .error).padding(.horizontal, theme.metrics.section) }
                }
                .frame(maxHeight: theme.metrics.dialogErrorLimit)
            }
            DialogDivider().padding(.horizontal, theme.metrics.section)
            actions().padding(.horizontal, theme.metrics.section)
        }
    }
}
