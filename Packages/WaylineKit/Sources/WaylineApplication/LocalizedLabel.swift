import Foundation

extension Bundle {
    /// Dynamic settings and log labels may also be shared entries in Localizable.
    func localizedLabel(_ key: String, table: String) -> String {
        let missing = "\u{0}"
        let label = localizedString(forKey: key, value: missing, table: table)
        return label == missing ? localizedString(forKey: key, value: nil, table: nil) : label
    }
}
