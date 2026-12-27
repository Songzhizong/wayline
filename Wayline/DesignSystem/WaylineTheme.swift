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
        var largeMetric = Font.system(size: 28, weight: .bold)
        var metric = Font.system(size: 22, weight: .bold)
        var settingSymbol = Font.system(size: 16, weight: .medium)
        var featureSymbol = Font.system(size: 22, weight: .medium)
        var dialogTitle = Font.system(size: 18, weight: .semibold)
        var dialogSymbol = Font.system(size: 21, weight: .medium)
        var sheetTitle = Font.system(size: 24, weight: .bold)
        var itemTitle = Font.system(size: 22, weight: .bold)
        var contentTitle = Font.system(size: 18, weight: .semibold)
        var mediumCardTitle = Font.system(size: 15, weight: .semibold)
        var cardTitle = Font.system(size: 16, weight: .semibold)
        var section = Font.system(size: 14, weight: .semibold)
        var secondaryNavigation = Font.system(size: 13, weight: .medium)
        var navigation = Font.system(size: 14, weight: .medium)
        var navigationSymbol = Font.system(size: 13, weight: .medium)
        var label = Font.system(size: 14, weight: .medium)
        var inputSize: CGFloat = 13
        var input: Font { .system(size: inputSize) }
        var button = Font.system(size: 13, weight: .medium)
        var body = Font.system(size: 14)
        var compactBody = Font.system(size: 13)
        var formLabel = Font.system(size: 13)
        var settingStatus = Font.system(size: 13, weight: .medium)
        var fieldIcon = Font.system(size: 14)
        var rowIcon = Font.system(size: 20)
        var caption = Font.system(size: 12)
        var welcome = Font.system(size: 37, weight: .bold)
        var compactWelcome = Font.system(size: 30, weight: .bold)
    }

    struct ButtonMetrics {
        let height, inset, ghostInset, gap, radius, symbol: CGFloat
        let font: Font
    }

    struct Metrics: Sendable {
        var list = ListMetrics()
        var badge = BadgeMetrics()
        var feedback = FeedbackMetrics()
        var small: CGFloat = 8, medium: CGFloat = 12, large: CGFloat = 16, section: CGFloat = 24
        var cardGap: CGFloat = 12, cardInset: CGFloat = 16, cardVertical: CGFloat = 12
        var cardContentGap: CGFloat = 10, titleGap: CGFloat = 4
        var detailIcon: CGFloat = 40
        var smallSheet: CGFloat = 400, sheetWidth: CGFloat = 510, largeSheet: CGFloat = 640, editorSheet: CGFloat = 800
        var dialogIcon: CGFloat = 28, sheetIcon: CGFloat = 36, sheetLimit: CGFloat = 740
        var dialogErrorLimit: CGFloat = 88
        var workspaceWidth: CGFloat = 860, workspaceHeight: CGFloat = 660

        func dialogLimit(_ available: CGFloat, fullHeight: Bool = false) -> CGFloat {
            let height = max(380, available - section)
            return fullHeight ? height : min(sheetLimit, height)
        }

        var fragmentHeight: CGFloat = 300
        var cardRadius: CGFloat = 12, groupRadius: CGFloat = 9, fieldRadius: CGFloat = 6
        var buttonRadius: CGFloat = 6, iconRadius: CGFloat = 5
        var navigationIcon: CGFloat = 20, compactIcon: CGFloat = 18, sectionIcon: CGFloat = 22
        var fieldRingWidth: CGFloat = 3
        var fieldHeight: CGFloat = 30, segmentHeight: CGFloat = 26, rowHeight: CGFloat = 50
        var settingDetailGap: CGFloat = 4
        var shortControlWidth: CGFloat = 140, standardControlWidth: CGFloat = 190, wideControlWidth: CGFloat = 240
        var formLabelGap: CGFloat = 5, formRowGap: CGFloat = 10
        var fieldInset: CGFloat = 10, compactFieldInset: CGFloat = 8, fieldActionGap: CGFloat = 4
        var shortNumberWidth: CGFloat = 88
        var welcomeRadius: CGFloat = 21
        var secondaryHeight: CGFloat = 28

        func button(_ size: ControlSize, fonts: Typography) -> ButtonMetrics {
            switch size {
            case .large, .extraLarge:
                ButtonMetrics(height: secondaryHeight, inset: large, ghostInset: 10, gap: 6, radius: buttonRadius,
                              symbol: 14, font: fonts.button)
            case .regular:
                ButtonMetrics(height: secondaryHeight, inset: medium, ghostInset: 10, gap: 6, radius: buttonRadius,
                              symbol: 14, font: fonts.button)
            default:
                ButtonMetrics(height: 24, inset: 9, ghostInset: 8, gap: 4, radius: 5,
                              symbol: 13, font: fonts.caption.weight(.medium))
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
