import SwiftUI

@MainActor enum WaylineClipboard {
    @discardableResult
    static func write(_ value: String, to board: NSPasteboard = .general) -> Bool {
        board.clearContents()
        return board.setString(value, forType: .string)
    }
}

struct WaylineCopyButton: View {
    @Environment(\.waylineNotify) private var notify
    let title: String
    var symbol = "doc.on.doc"
    let value: @MainActor () async -> String?
    @ViewState private var request: UUID?

    var body: some View {
        Button { request = UUID() } label: {
            Label { Text(verbatim: title).lineLimit(1) } icon: { Image(systemName: symbol) }
        }
        .help(title)
        .onDisappear { request = nil }
        .task(id: request) {
            guard request != nil else { return }
            let text = await value()
            guard !Task.isCancelled else { return }
            notify.copy(text)
        }
    }
}
