import SwiftUI
import os
import WaylineDomain

struct WaylineTheme: Sendable {
    struct Palette: Sendable {
        var page, card, field, group, line: Color
        var ink, muted, accent, secondaryAction, action: Color
        var indigo, mint, success, warning, error: Color
    }

    struct Typography: Sendable {
        var pageTitle = Font.system(size: 28, weight: .bold)
        var dialogTitle = Font.system(size: 22, weight: .semibold)
        var dialogSymbol = Font.system(size: 24, weight: .semibold)
        var sheetTitle = Font.system(size: 24, weight: .bold)
        var itemTitle = Font.system(size: 22, weight: .bold)
        var cardTitle = Font.system(size: 18, weight: .semibold)
        var section = Font.system(size: 16, weight: .semibold)
        var label = Font.system(size: 15, weight: .semibold)
        var inputSize: CGFloat = 15
        var input: Font { .system(size: inputSize) }
        var button = Font.system(size: 15, weight: .medium)
        var body = Font.system(size: 14)
        var compactBody = Font.system(size: 13)
        var formLabel = Font.system(size: 15, weight: .medium)
        var settingStatus = Font.system(size: 13, weight: .medium)
        var fieldIcon = Font.system(size: 17)
        var rowIcon = Font.system(size: 20)
        var caption = Font.system(size: 12)
        var welcome = Font.system(size: 37, weight: .bold)
        var compactWelcome = Font.system(size: 30, weight: .bold)
    }

    struct ButtonMetrics {
        let height, inset, gap, radius, symbol: CGFloat
        let font: Font
    }

    struct Metrics: Sendable {
        var list = ListMetrics()
        var badge = BadgeMetrics()
        var feedback = FeedbackMetrics()
        var small: CGFloat = 8, medium: CGFloat = 12, large: CGFloat = 16, section: CGFloat = 24
        var cardGap: CGFloat = 14, cardInset: CGFloat = 19, cardVertical: CGFloat = 14
        var smallSheet: CGFloat = 400, sheetWidth: CGFloat = 510, largeSheet: CGFloat = 640, editorSheet: CGFloat = 800
        var dialogIcon: CGFloat = 44, sheetIcon: CGFloat = 48, sheetLimit: CGFloat = 740
        var dialogErrorLimit: CGFloat = 88
        var workspaceWidth: CGFloat = 860, workspaceHeight: CGFloat = 660

        func dialogLimit(_ available: CGFloat, fullHeight: Bool = false) -> CGFloat {
            let height = max(380, available - section)
            return fullHeight ? height : min(sheetLimit, height)
        }

        var fragmentHeight: CGFloat = 300
        var cardRadius: CGFloat = 16, groupRadius: CGFloat = 12, fieldRadius: CGFloat = 10
        var buttonRadius: CGFloat = 9, iconRadius: CGFloat = 6
        var fieldHeight: CGFloat = 36, rowHeight: CGFloat = 50
        var detailedRowHeight: CGFloat = 64, settingDetailGap: CGFloat = 4
        var shortControlWidth: CGFloat = 140, standardControlWidth: CGFloat = 190, wideControlWidth: CGFloat = 240
        var formLabelGap: CGFloat = 6, formRowGap: CGFloat = 14
        var fieldInset: CGFloat = 14, compactFieldInset: CGFloat = 12, shortNumberWidth: CGFloat = 88
        var welcomeRadius: CGFloat = 21
        var primaryHeight: CGFloat = 36, secondaryHeight: CGFloat = 34

        func button(_ size: ControlSize, fonts: Typography) -> ButtonMetrics {
            switch size {
            case .large, .extraLarge:
                ButtonMetrics(height: primaryHeight, inset: large, gap: 6, radius: buttonRadius,
                              symbol: 16, font: fonts.button)
            case .regular:
                ButtonMetrics(height: secondaryHeight, inset: medium, gap: 6, radius: buttonRadius,
                              symbol: 15, font: fonts.body.weight(.medium))
            default:
                ButtonMetrics(height: 28, inset: 10, gap: 4, radius: 7,
                              symbol: 14, font: fonts.compactBody.weight(.medium))
            }
        }
    }

    var surface: SurfaceStyle = .frost
    var light, dark: Palette
    var fonts = Typography()
    var metrics = Metrics()

    static let standard = Self(
        light: Palette(
            page: .rgb(0xEFF2F9), card: .white,
            field: .white, group: .rgb(0xFCFDFF), line: .rgb(0xD7DCE7),
            ink: .rgb(0x191A1E), muted: .rgb(0x666A75), accent: .rgb(0x0878FF),
            secondaryAction: .rgb(0xEAEBEF), action: .rgb(0x0875ED),
            indigo: .rgb(0x5865F2), mint: .rgb(0x05AF8A),
            success: .rgb(0x128148), warning: .rgb(0xAC5B00), error: .rgb(0xCB3535)),
        dark: Palette(
            page: .rgb(0x191B22), card: .rgb(0x30333D),
            field: .rgb(0x191C24), group: .rgb(0x2E3240), line: .rgb(0x4C5160),
            ink: .rgb(0xF5F6FA), muted: .rgb(0xB4B8C6), accent: .rgb(0x55A7FF),
            secondaryAction: .rgb(0x404554), action: .rgb(0x1175E8),
            indigo: .rgb(0x818CF8), mint: .rgb(0x30D8B0),
            success: .rgb(0x36D488), warning: .rgb(0xFFB547), error: .rgb(0xFF7979))
    )

    final class Resolved: Sendable {
        let materials: Materials
        let colors: Palette
        let fonts: Typography
        let metrics: Metrics
        let increasedContrast: Bool

        fileprivate init(theme: WaylineTheme, appearance: ThemeAppearance) {
            var palette = appearance.dark ? theme.dark : theme.light
            if appearance.contrast {
                palette.ink = appearance.dark ? .white : .black
                palette.muted = palette.ink.opacity(0.84)
                palette.line = palette.ink.opacity(0.55)
            }
            colors = palette
            fonts = theme.fonts
            metrics = theme.metrics
            increasedContrast = appearance.contrast
            materials = Materials(style: theme.surface, colors: palette, dark: appearance.dark, contrast: appearance.contrast,
                                  reduceTransparency: appearance.reduceTransparency, reduceMotion: appearance.reduceMotion)
        }
    }
}

private extension Color {
    static func rgb(_ value: UInt32) -> Color {
        Color(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255,
              blue: Double(value & 255) / 255)
    }
}

private struct ThemeAppearance: Hashable, Sendable {
    let dark, contrast, reduceTransparency, reduceMotion: Bool
}

/// Each mounted control carries one reference. Windows and sheets still resolve
/// their own appearance and accessibility settings from their local environment.
private final class ThemeVariants: Sendable {
    static let standard = ThemeVariants(.standard)
    static let solid: ThemeVariants = {
        var theme = WaylineTheme.standard
        theme.surface = .solid
        return ThemeVariants(theme)
    }()

    let theme: WaylineTheme
    private let resolved = OSAllocatedUnfairLock(initialState: [ThemeAppearance: WaylineTheme.Resolved]())

    init(_ theme: WaylineTheme) { self.theme = theme }

    func value(for appearance: ThemeAppearance) -> WaylineTheme.Resolved {
        resolved.withLock { variants in
            if let existing = variants[appearance] { return existing }
            let value = WaylineTheme.Resolved(theme: theme, appearance: appearance)
            variants[appearance] = value
            return value
        }
    }
}

private enum WaylineThemeKey: EnvironmentKey {
    static let defaultValue: WaylineTheme.Resolved? = nil
}

extension EnvironmentValues {
    fileprivate var resolvedWaylineTheme: WaylineTheme.Resolved? {
        get { self[WaylineThemeKey.self] }
        set { self[WaylineThemeKey.self] = newValue }
    }

    var wayline: WaylineTheme.Resolved {
        // Standalone hosting views can also use the controls without installing a theme.
        resolvedWaylineTheme ?? ThemeVariants.standard.value(for: ThemeAppearance(dark: colorScheme == .dark,
            contrast: colorSchemeContrast == .increased, reduceTransparency: accessibilityReduceTransparency,
            reduceMotion: accessibilityReduceMotion))
    }
}

private struct ThemeProvider: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let variants: ThemeVariants

    func body(content: Content) -> some View {
        let appearance = ThemeAppearance(dark: scheme == .dark, contrast: contrast == .increased,
                                        reduceTransparency: reduceTransparency, reduceMotion: reduceMotion)
        content.environment(\.resolvedWaylineTheme, variants.value(for: appearance))
    }
}

extension View {
    func waylineTheme(_ theme: WaylineTheme) -> some View {
        modifier(ThemeProvider(variants: ThemeVariants(theme)))
    }

    func waylineStandardTheme(solid: Bool) -> some View {
        modifier(ThemeProvider(variants: solid ? .solid : .standard))
    }
}

extension WaylineTheme.Palette {
    func latencyColor(_ level: KernelSettings.SpeedTest.LatencyLevel?) -> Color {
        switch level {
        case .fast: success
        case .medium: warning
        case .slow, .unavailable: error
        case nil: muted
        }
    }
}

extension KernelSettings.SpeedTest.LatencyLevel {
    // A solid fill keeps small white digits readable over translucent menus.
    var menuFill: NSColor {
        let rgb: Int = switch self {
        case .fast: 0x1EB51E
        case .medium: 0xFF8700
        case .slow, .unavailable: 0xDA0003
        }
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
