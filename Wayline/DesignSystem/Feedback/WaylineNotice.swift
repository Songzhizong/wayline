import SwiftUI

/// Non-blocking feedback. The caller supplies a safe message and owns any recovery or dismissal.
struct WaylineNotice<Actions: View>: View {
    enum Kind {
        case info, success, warning, error
        var tone: WaylineStatusTone {
            switch self {
            case .info: .info
            case .success: .success
            case .warning: .warning
            case .error: .error
            }
        }
    }
    @Environment(\.wayline) private var theme
    private let message: String
    private let title: String?
    private let kind: Kind
    private let inline: Bool
    private var onDismiss: (() -> Void)?
    private let actions: Actions

    init(_ message: String, kind: Kind = .warning, title: String? = nil, inline: Bool = false,
         @ViewBuilder actions: () -> Actions) {
        self.message = message
        self.title = title
        self.kind = kind
        self.inline = inline
        self.actions = actions()
    }

    init(_ message: String, kind: Kind = .warning, title: String? = nil, inline: Bool = false) where Actions == EmptyView {
        self.init(message, kind: kind, title: title, inline: inline) { EmptyView() }
    }

    func dismissible(_ action: @escaping () -> Void) -> Self {
        var notice = self
        notice.onDismiss = action
        return notice
    }

    private var copy: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(title).font(theme.fonts.body.weight(.semibold)) }
            Text(verbatim: message).font(theme.fonts.compactBody)
                .foregroundStyle(title != nil || theme.increasedContrast ? theme.colors.ink : kind.tone.color(theme.colors))
        }
        .multilineTextAlignment(.leading).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        let color = kind.tone.color(theme.colors)
        let shape = RoundedRectangle(cornerRadius: theme.metrics.fieldRadius)
        HStack(alignment: .firstTextBaseline, spacing: theme.metrics.small) {
            Image(systemName: kind.tone.symbol)
                .font(.system(size: theme.metrics.feedback.smallSymbol))
                .foregroundStyle(color).accessibilityHidden(true)
            Group {
                if Actions.self == EmptyView.self {
                    copy
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: theme.metrics.medium) {
                            copy.fixedSize()
                            Spacer(minLength: 0)
                            actions.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: theme.metrics.small) { copy; actions }
                    }
                }
            }.frame(maxWidth: inline ? nil : .infinity, alignment: .leading)
            if let onDismiss {
                Button("关闭提示", systemImage: "xmark", action: onDismiss)
                    .labelStyle(.iconOnly).buttonStyle(.waylineIcon).controlSize(.small).help("关闭提示")
            }
        }
        .padding(.vertical, inline ? 0 : theme.metrics.small)
        .padding(.horizontal, inline ? 0 : theme.metrics.medium)
        .background {
            if !inline {
                shape.fill(color.opacity(theme.metrics.feedback.noticeFill))
                    .overlay { if theme.increasedContrast { shape.strokeBorder(color) } }
            }
        }
    }
}
