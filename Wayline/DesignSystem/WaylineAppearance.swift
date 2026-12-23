import SwiftUI
import WaylineDomain

extension View {
    func waylineAppearance(_ appearance: AppSettings.Appearance) -> some View {
        let scheme: ColorScheme? = switch appearance.scheme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
        return waylineStandardTheme(solid: appearance.reduceTransparency).preferredColorScheme(scheme)
    }
}
