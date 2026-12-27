import SwiftUI

@MainActor enum RetiredServiceConfirmation {
    static func requestFingerprint() throws -> String {
        let alert = NSAlert()
        alert.messageText = String(localized: "核对旧服务的发布证书", table: "Runtime")
        alert.informativeText = String(localized: "从原安装包的安装说明中复制证书 SHA-1 指纹。这次授权仅用于移除已停止的旧服务。", table: "Runtime")
        var fingerprint = ""
        let field = WaylineTextField(title: String(localized: "40 位证书指纹", table: "Runtime"),
                                     text: Binding(get: { fingerprint }, set: { fingerprint = $0 }),
                                     size: .compact, autofocus: true)
            .frame(width: 360)
            .padding(WaylineTheme.standard.metrics.fieldRingWidth)
        let accessory = NSHostingView(rootView: field)
        accessory.setFrameSize(accessory.fittingSize)
        alert.accessoryView = accessory
        alert.addButton(withTitle: String(localized: "核对指纹", table: "Runtime"))
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        return fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}
