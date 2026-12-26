import SwiftUI

private enum DialogHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 720
}

extension EnvironmentValues {
    var dialogHeight: CGFloat {
        get { self[DialogHeightKey.self] }
        set { self[DialogHeightKey.self] = newValue }
    }
}

enum DialogSize {
    case small, standard, large, editor, fullHeightEditor

    func width(_ m: WaylineTheme.Metrics) -> CGFloat {
        switch self {
        case .small: m.smallSheet
        case .standard: m.sheetWidth
        case .large: m.largeSheet
        case .editor, .fullHeightEditor: m.editorSheet
        }
    }
}

private struct DialogSurface: ViewModifier {
    @Environment(\.wayline) private var theme

    func body(content: Content) -> some View {
        content
            .font(theme.fonts.body)
            .foregroundStyle(theme.colors.ink)
            .tint(theme.colors.accent)
            .background { WaylineWindowBackground(dialog: true) }
            .presentationSizing(.fitted)
    }
}

extension View {
    func dialogSurface() -> some View { modifier(DialogSurface()) }
}

// Keep controls outside the scrolling body as the parent or the form changes size.
struct DialogLayout<Header: View, Content: View, Footer: View>: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dialogHeight) private var available
    @ViewState private var measured: CGFloat = 160
    @ViewState private var headingHeight: CGFloat = 48
    @ViewState private var footerHeight: CGFloat = 49

    let size: DialogSize
    var surfaceTint: Color? = nil
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        let m = theme.metrics
        let fullHeight = size == .fullHeightEditor
        let limit = m.dialogLimit(available, fullHeight: fullHeight)
        let chrome = 2 * (m.section + m.large) + headingHeight + footerHeight
        let bodyHeight = max(0, limit - chrome)
        VStack(alignment: .leading, spacing: m.large) {
            header()
                .padding(.horizontal, m.section)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { headingHeight = $0 }
            WaylineScrollView {
                VStack(alignment: .leading, spacing: m.large) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: !fullHeight)
                    .padding(.horizontal, m.section)
                    .padding(.vertical, 3)
                    .frame(idealHeight: fullHeight ? bodyHeight : nil)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { measured = $0 }
            }
            .frame(idealHeight: fullHeight ? bodyHeight : min(measured, bodyHeight))
            footer()
                .padding(.horizontal, m.section)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { footerHeight = $0 }
        }
        .padding(.vertical, m.section)
        .frame(width: size.width(m))
        .frame(maxHeight: limit)
        .background(DialogSizer(height: fullHeight ? limit : min(limit, chrome + measured)))
        .background { surfaceTint }
        .dialogSurface()
    }
}

// macOS can retain the initial sheet frame after a disclosure or editor mode changes.
// Resize only the attached sheet. Its scroll view absorbs the difference during layout.
struct DialogSizer: NSViewRepresentable {
    let height: CGFloat
    func makeNSView(context: Context) -> SizingView { SizingView() }
    func updateNSView(_ view: SizingView, context: Context) {
        if view.target != height {
            view.target = height
            view.schedule()
        }
    }

    final class SizingView: NSView {
        var target: CGFloat = 0
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        func schedule() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let sheet = window, sheet.sheetParent != nil,
                      let size = sheet.contentView?.bounds.size, target > 0, abs(size.height - target) > 1 else { return }
                sheet.setContentSize(NSSize(width: size.width, height: target))
            }
        }
    }
}
