import SwiftUI

/// Shared artwork for section headings and the corresponding resource shortcuts.
extension WaylineSectionIcon {
    static let network = Self("network", .blue)
    static let connection = Self("arrow.left.arrow.right", .blue)
    static let options = Self("slider.horizontal.3", .indigo)
    static let advanced = Self("gearshape", .indigo)
    static let domain = Self("globe", .cyan)
    static let credentials = Self("key", .orange)
    static let tls = Self("lock.shield", .green)
    static let identity = Self("shield", .green)
    static let protection = Self("checkmark.shield", .green)
    static let readOnly = Self("lock.fill", .gray)
    static let storage = Self("internaldrive", .indigo)
    static let clock = Self("clock", .orange)
    static let document = Self("doc.text", .blue)
    static let port = Self("cable.connector", .blue)
    static let policyGroup = Self("square.3.layers.3d", .indigo)
    static let groups = Self("point.3.connected.trianglepath.dotted", .purple)
}
