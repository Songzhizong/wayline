import AppKit

@MainActor enum RetiredServiceConfirmation {
    static func requestFingerprint() throws -> String {
        let alert = NSAlert()
        alert.messageText = String(localized: "核对旧服务的发布证书", table: "Runtime")
        alert.informativeText = String(localized: "从原安装包的安装说明中复制证书 SHA-1 指纹。这次授权仅用于移除已停止的旧服务。", table: "Runtime")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = String(localized: "40 位证书指纹", table: "Runtime")
        field.setAccessibilityLabel(field.placeholderString)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "核对指纹", table: "Runtime"))
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}
