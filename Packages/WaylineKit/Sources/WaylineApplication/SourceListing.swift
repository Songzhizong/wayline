import Foundation
import WaylineDomain

public extension SourceRow {
    var displayPort: String {
        guard let value = values["port"], let port = UInt16(value), port > 0 else { return "—" }
        return String(port)
    }
}

public extension SourceDocument {
    func displayServer(_ row: SourceRow) -> String {
        guard let host = row.values["server"], !host.isEmpty else { return "—" }
        return hidesName(host) || host.contains("@") ? "••••" : host
    }
}

/// A filtered view of a single snapshot. Keep row IDs in merged order for editing.
public struct SourceListing: Sendable {
    public enum Scope: Sendable { case all, original, custom, removed, prepend, append }

    public struct Block: Identifiable, Sendable {
        public struct ID: Hashable, Sendable {
            let origin: ResourceOrigin
            let occurrence: Int
        }

        public let id: ID
        public var origin: ResourceOrigin { id.origin }
        public let rows: ArraySlice<SourceRow>
    }

    public let rows: [SourceRow]
    public let types: [String]
    public let blocks: [Block]

    // Run on the generic executor and cooperate with cancellation during rapid typing.
    public static func make(_ document: SourceDocument, kind: ResourceKind, scope: Scope,
                            type: String, query: String, behavior: String = "") async throws -> Self {
        let source: [SourceRow]
        switch scope {
        case .removed: source = document.removed[kind] ?? []
        case .custom: source = (document.conflicts[kind] ?? []) + document[kind]
        default: source = document[kind]
        }
        let all = scope == .all || scope == .removed
        let unfiltered = all && type.isEmpty && query.isEmpty && behavior.isEmpty
        var rows = unfiltered ? source : []
        var types = Set<String>()
        var starts: [Int] = []
        var last: ResourceOrigin?
        for (index, row) in source.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            switch scope {
            case .custom where !row.origin.custom, .original where row.origin.custom,
                 .prepend where row.origin != .prepend, .append where row.origin != .append:
                continue
            default: break
            }
            let category = row.displayType(kind)
            if !category.isEmpty { types.insert(category) }
            if !unfiltered {
                guard behavior.isEmpty || row.values["behavior"] == behavior else { continue }
                guard type.isEmpty || category == type else { continue }
                guard query.isEmpty || row.title.localizedCaseInsensitiveContains(query) ||
                        (kind != .rules && (category.localizedCaseInsensitiveContains(query) ||
                                            row.detail.localizedCaseInsensitiveContains(query))) ||
                        (kind == .nodes && (document.displayServer(row).localizedCaseInsensitiveContains(query) ||
                                            row.displayPort.contains(query))) else { continue }
                rows.append(row)
            }
            if kind == .rules && scope != .removed && last != row.origin {
                starts.append(unfiltered ? index : rows.count - 1)
                last = row.origin
            }
        }
        // A premature MATCH may split the original rules into several distinct runs.
        var occurrences = [ResourceOrigin: Int]()
        let blocks = starts.indices.map { i in
            let start = starts[i]
            let end = i + 1 < starts.count ? starts[i + 1] : rows.count
            let origin = rows[start].origin
            let id = Block.ID(origin: origin, occurrence: occurrences[origin, default: 0])
            occurrences[origin, default: 0] += 1
            return Block(id: id, rows: rows[start..<end])
        }
        return Self(rows: rows, types: types.sorted(), blocks: blocks)
    }
}
