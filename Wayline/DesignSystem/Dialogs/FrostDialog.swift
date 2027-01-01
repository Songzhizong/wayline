import SwiftUI

struct FrostDialog<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let size: DialogSize
    let title: String
    let subtitle: String
    let symbol: String
    var icon: AnyView?
    var tint: Color?
    var source: String?
    var sourceIcon: Image?
    var headerAccessory: AnyView?
    var helpContent: AnyView?
    var footerAccessory: AnyView?
    var leadingAction: AnyView?
    var error: String?
    var busy = false
    var destructive = false
    var enabled = true
    var shortcut: DialogShortcut = .submit
    var cancelTitle: String? = String(localized: "取消")
    var cancel: (() -> Void)?
    let primary: String?
    let submit: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        DialogLayout(size: size) {
            DialogHeader(size: size, title: title, subtitle: subtitle, symbol: symbol, icon: icon, tint: tint,
                         source: source, sourceIcon: sourceIcon, accessory: headerAccessory, helpContent: helpContent, destructive: destructive)
        } content: {
            content()
        } footer: {
            DialogFooter(accessory: footerAccessory, error: error) {
                HStack {
                    leadingAction
                    Spacer(minLength: 0)
                    DialogActions(busy: busy, destructive: destructive, enabled: enabled, shortcut: shortcut,
                                  cancelTitle: cancelTitle, cancel: cancel, primary: primary, submit: submit)
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy || shortcut == .save)
        .onExitCommand {
            guard !busy else { return }
            if let cancel { cancel() } else { dismiss() }
        }
    }
}
