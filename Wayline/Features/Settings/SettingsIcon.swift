import SwiftUI

/// Settings cards keep tinted symbol tiles even when the same feature has custom artwork elsewhere.
@MainActor
enum SettingsIcon {
    static let ports: some View = WaylineSectionTile(color: .blue) { PortJack() }
    static let network = WaylineSectionIcon("network", .blue)
    static let address = WaylineSectionIcon("link", .purple)
    static let localNetwork = WaylineSectionIcon("wifi", .green)
    static let routing = WaylineSectionIcon("arrow.triangle.branch", .indigo)
    static let networkChange = WaylineSectionIcon("arrow.triangle.2.circlepath", .green)
    static let dns = WaylineSectionIcon("globe", .cyan)
    static let advanced = WaylineSectionIcon.options

    static let startup = WaylineSectionIcon("power", .green)
    static let window = WaylineSectionIcon("macwindow", .indigo)
    static let appearance = WaylineSectionIcon("paintpalette", .purple)
    static let menuBar = WaylineSectionIcon("menubar.rectangle", .indigo)
    static let environment = WaylineSectionIcon("desktopcomputer", .blue)

    static let core = WaylineSectionIcon("cpu", .orange)
    static let keepAlive = WaylineSectionIcon("waveform.path.ecg", .green)
    static let process = WaylineSectionIcon("app.connected.to.app.below.fill", .purple)
    static let sniffing = WaylineSectionIcon("magnifyingglass", .cyan)
    static let latency = WaylineSectionIcon("speedometer", .green)
    static let schedule = WaylineSectionIcon.clock
    static let geoIP = WaylineSectionIcon("globe.asia.australia.fill", .cyan)
    static let validation = WaylineSectionIcon("checkmark.shield", .green)

    static let apps = WaylineSectionIcon("app.badge", .indigo)
    static let recovery = WaylineSectionIcon("arrow.counterclockwise", .orange)
    static let logs = WaylineSectionIcon.document
    static let diagnostics = WaylineSectionIcon("stethoscope", .green)
    static let data = WaylineSectionIcon.storage
    static let cache = WaylineSectionIcon("trash", .gray)
    static let backup = WaylineSectionIcon("archivebox", .indigo)

    private struct PortJack: View {
        var body: some View {
            Path { path in
                path.addLines([CGPoint(x: 1, y: 2), CGPoint(x: 13, y: 2),
                               CGPoint(x: 13, y: 10), CGPoint(x: 10, y: 10),
                               CGPoint(x: 10, y: 12), CGPoint(x: 4, y: 12), CGPoint(x: 4, y: 10),
                               CGPoint(x: 1, y: 10)])
                path.closeSubpath()
                for x in [4, 6, 8, 10] {
                    path.move(to: CGPoint(x: x, y: 2))
                    path.addLine(to: CGPoint(x: x, y: 4))
                }
            }
            .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            .frame(width: 14, height: 14)
        }
    }
}
