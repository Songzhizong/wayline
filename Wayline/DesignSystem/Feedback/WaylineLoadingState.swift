import SwiftUI

struct WaylineLoadingState: View {
    enum Style { case content, local, inline }
    @Environment(\.wayline) private var theme
    private let title: String
    private let style: Style
    private let delayed: Bool

    init(_ title: String, style: Style = .content, delayed: Bool = false) {
        self.title = title
        self.style = style
        self.delayed = delayed
    }

    var body: some View {
        if style == .inline {
            ProgressView().controlSize(.small).accessibilityLabel(title)
        } else if delayed {
            DelayedIndicator(delay: theme.metrics.feedback.delay) { indicator }
        } else {
            indicator
        }
    }

    private var indicator: some View {
        let layout = style == .content
            ? AnyLayout(VStackLayout(spacing: theme.metrics.medium))
            : AnyLayout(HStackLayout(spacing: theme.metrics.small))
        return layout {
            ProgressView().controlSize(style == .content ? .regular : .small).accessibilityHidden(true)
            Text(title).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
        }
        .accessibilityElement(children: .combine)
        .frame(maxWidth: style == .content ? .infinity : nil, maxHeight: style == .content ? .infinity : nil)
    }
}

/// Reserve layout immediately. Only explicitly delayed content needs a task.
private struct DelayedIndicator<Content: View>: View {
    let delay: Duration
    @ViewBuilder let content: () -> Content
    @ViewState private var visible = false

    var body: some View {
        content().opacity(visible ? 1 : 0).accessibilityHidden(!visible)
            .task {
                do { try await Task.sleep(for: delay) } catch { return }
                visible = true
            }
            .onDisappear { visible = false }
    }
}
