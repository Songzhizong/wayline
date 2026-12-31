import AppKit

/// Keep the range anchor local to the open sidebar, separate from saved filters.
struct SourceSelection<ID: Hashable> {
    private var anchor: ID?

    @MainActor
    mutating func select(_ id: ID?, in order: [ID], selection: inout Set<ID>,
                         modifiers: NSEvent.ModifierFlags = NSApp.currentEvent?.modifierFlags ?? []) {
        guard let id else {
            selection.removeAll()
            anchor = nil
            return
        }
        let command = modifiers.contains(.command)
        if modifiers.contains(.shift),
           let start = anchor.flatMap({ selection.contains($0) ? order.firstIndex(of: $0) : nil })
                ?? order.firstIndex(where: selection.contains),
           let end = order.firstIndex(of: id) {
            anchor = order[start]
            let range = order[min(start, end)...max(start, end)]
            if command { selection.formUnion(range) }
            else { selection = Set(range) }
        } else if command && selection.remove(id) != nil {
            if anchor == id { anchor = order.first(where: selection.contains) }
        } else {
            if command { selection.insert(id) }
            else { selection = [id] }
            anchor = id
        }
    }
}
