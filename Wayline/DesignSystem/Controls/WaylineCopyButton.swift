import SwiftUI

@MainActor enum WaylineClipboard {
    @discardableResult
    static func write(_ value: String, to board: NSPasteboard = .general) -> Bool {
        board.clearContents()
        return board.setString(value, forType: .string)
    }
}

struct WaylineCopyButton: View {
    let title: String
    var symbol = "doc.on.doc"
    let value: @MainActor () async -> String?
    @ViewState private var request: UUID?
    @ViewState private var success: Bool?

    var body: some View {
        let result = success.map { $0 ? String(localized: "已复制") : String(localized: "复制失败") }
        Button {
            request = UUID()
        } label: {
            Label {
                ZStack {
                    Text(title).hidden()
                    Text("复制失败").hidden()
                    Text(result ?? title)
                }.lineLimit(1)
            } icon: {
                Image(systemName: success.map { $0 ? "checkmark" : "exclamationmark.triangle" } ?? symbol)
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(result ?? "")
        .help(result ?? title)
        .onDisappear { request = nil; success = nil }
        .task(id: request) {
            guard request != nil else { return }
            let text = await value()
            guard !Task.isCancelled else { return }
            success = text.map { WaylineClipboard.write($0) } ?? false
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            if !Task.isCancelled { success = nil }
        }
    }
}
