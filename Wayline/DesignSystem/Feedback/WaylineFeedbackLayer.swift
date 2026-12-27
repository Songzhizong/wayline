import SwiftUI

/// Notifications belong to the presenting window or sheet, never to a global queue.
struct WaylineNotify: Sendable {
    let present: @MainActor @Sendable (WaylineStatus) -> Void

    @MainActor func callAsFunction(_ message: String, _ tone: WaylineStatusTone = .success) {
        present(WaylineStatus(message, tone))
    }

    @MainActor func copy(_ text: String?) {
        if let text, WaylineClipboard.write(text) { self(String(localized: "已复制")) }
        else { self(String(localized: "复制失败"), .error) }
    }
}

private enum NotifyKey: EnvironmentKey {
    static let defaultValue = WaylineNotify { _ in }
}

extension EnvironmentValues {
    var waylineNotify: WaylineNotify {
        get { self[NotifyKey.self] }
        set { self[NotifyKey.self] = newValue }
    }
}

extension View {
    func waylineFeedbackLayer() -> some View { modifier(FeedbackLayer()) }

    func waylineValidationBounds() -> some View {
        transformAnchorPreference(key: ValidationKey.self, value: .bounds) { target, bounds in
            target?.field = bounds
        }
    }
}

private struct FeedbackLayer: ViewModifier {
    struct Notification: Identifiable {
        let id = UUID()
        let status: WaylineStatus
    }

    @ViewState private var notification: Notification?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.wayline) private var theme

    func body(content: Content) -> some View {
        content
            .environment(\.waylineNotify, WaylineNotify { status in
                notification = Notification(status: status)
            })
            .overlay(alignment: .top) {
                ZStack {
                    if let notification {
                        toast(notification.status)
                            .transition(reduceMotion ? .opacity : .offset(y: -10).combined(with: .opacity))
                    }
                }
                .padding(.top, 10)
                .animation(.easeOut(duration: 0.16), value: notification != nil)
            }
            .task(id: notification?.id) {
                guard let current = notification else { return }
                AccessibilityNotification.Announcement(current.status.title).post()
                do { try await Task.sleep(for: .seconds(current.status.tone == .success ? 3 : 5)) }
                catch { return }
                if notification?.id == current.id { notification = nil }
            }
            .overlayPreferenceValue(ValidationKey.self) { target in
                if let target {
                    GeometryReader { proxy in
                        ValidationBubble(message: target.message, x: proxy[target.mark].midX,
                                         field: proxy[target.field], size: proxy.size)
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .transformPreference(ValidationKey.self) { $0 = nil }
    }

    private func toast(_ status: WaylineStatus) -> some View {
        HStack(spacing: 8) {
            Image(systemName: status.tone.symbol).foregroundStyle(status.tone.color(theme.colors))
                .accessibilityHidden(true)
            Text(verbatim: status.title).font(theme.fonts.compactBody)
                .foregroundStyle(theme.colors.ink).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Button("关闭提示", systemImage: "xmark") { notification = nil }
                .buttonStyle(.waylineIcon).controlSize(.small).help("关闭提示")
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(theme.materials.dialogBorder) }
        .shadow(color: .black.opacity(0.10), radius: 7, y: 3)
        .frame(maxWidth: 380).padding(.horizontal, 12)
    }
}

private struct ValidationTarget {
    let mark: Anchor<CGRect>
    var field: Anchor<CGRect>
    let message: String
    let hovered: Bool
}

private enum ValidationKey: PreferenceKey {
    static var defaultValue: ValidationTarget? { nil }

    static func reduce(value: inout ValidationTarget?, nextValue: () -> ValidationTarget?) {
        if let next = nextValue(), value == nil || next.hovered { value = next }
    }
}

struct WaylineValidationMark: View {
    @Environment(\.wayline) private var theme
    @ViewState private var hovered = false
    @ViewState private var visible = true
    let message: String
    let focused: Bool

    var body: some View {
        Image(systemName: "exclamationmark.circle")
            .font(theme.fonts.fieldIcon).foregroundStyle(theme.colors.error)
            .fixedSize().accessibilityLabel(Text(verbatim: message))
            .onHover { hovered = $0 }
            .onScrollVisibilityChange { visible = $0 }
            .anchorPreference(key: ValidationKey.self, value: .bounds) {
                visible && (focused || hovered)
                    ? ValidationTarget(mark: $0, field: $0, message: message, hovered: hovered) : nil
            }
    }
}

/// Resolve the mark in the host's coordinates so the bubble can cross scroll and section boundaries.
private struct ValidationBubble: View {
    @Environment(\.wayline) private var theme
    let message: String
    let x: CGFloat
    let field: CGRect
    let size: CGSize

    var body: some View {
        let above = field.minY >= 92 || field.minY > size.height - field.maxY
        let right = x >= min(280, size.width / 2)
        let width = max(0, min(300, (right ? x : size.width - x) + 16))
        let color = theme.colors.error
        let shape = RoundedRectangle(cornerRadius: 8)
        if CGRect(origin: .zero, size: size).contains(CGPoint(x: x, y: field.midY)) {
            Text(verbatim: message)
                .font(theme.fonts.caption).foregroundStyle(theme.increasedContrast ? theme.colors.ink : color)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(color.opacity(0.045), in: shape)
                .background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(color.opacity(theme.increasedContrast ? 0.8 : 0.20)) }
                .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                .frame(width: width, alignment: right ? .trailing : .leading)
                .overlay(alignment: above ? .bottom : .top) {
                    TriangleTip().fill(color.opacity(0.48)).frame(width: 10, height: 5)
                        .rotationEffect(above ? .zero : .degrees(180))
                        .offset(x: (right ? 1 : -1) * (width / 2 - 16), y: above ? 5 : -5)
                }
                .alignmentGuide(.top) { above ? $0.height : 0 }
                .frame(width: width, height: 0, alignment: .top)
                .offset(x: right ? x + 16 - width : x - 16, y: above ? field.minY - 8 : field.maxY + 8)
        }
    }
}

private struct TriangleTip: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: rect.maxX, y: 0))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}
