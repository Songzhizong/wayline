import SwiftUI
import WaylineDomain

// Keep identities stable while editing. Reopening the editor masks every row again.
struct HeaderFields: View {
    @ViewState var rows: [NodeHeader]
    @Binding var field: String

    var body: some View {
        ForEach(rows) { row in
            HStack(alignment: .bottom) {
                DialogField(title: String(localized: "名称"), text: value(row.id, \.name), prompt: "Host")
                DialogField(title: String(localized: "值"), text: value(row.id, \.value), secret: true)
                Button {
                    rows.removeAll { $0.id == row.id }
                    field = NodeHeader.field(rows)
                } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.waylineIcon).controlSize(.large).accessibilityLabel("移除请求头")
            }
        }
        Button("添加请求头", systemImage: "plus") {
            rows.append(NodeHeader())
            field = NodeHeader.field(rows)
        }.buttonStyle(.waylineGhost).controlSize(.small)
    }

    private func value(_ id: UUID, _ path: WritableKeyPath<NodeHeader, String>) -> Binding<String> {
        Binding(get: { rows.first { $0.id == id }?[keyPath: path] ?? "" }, set: { next in
            guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[i][keyPath: path] = next
            field = NodeHeader.field(rows)
        })
    }
}
