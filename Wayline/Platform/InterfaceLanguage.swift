import Foundation

extension RawRepresentable where RawValue == String {
    /// For display only. Stored settings and runtime identifiers keep their original raw values.
    var localizedTitle: String { NSLocalizedString(rawValue, comment: "") }
}
