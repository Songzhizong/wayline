import Foundation
import WaylineDomain
import Yams

/// Replace marked scalars in reverse source order so comments, ordering and unrelated fields survive.
enum ReferencePatch {
    static let unsafe = SourceIssue.invalid(String(localized: "无法安全同步引用，请在原始配置中同时修改名称和引用。", table: "Subscriptions"))

    private struct Position: Hashable {
        let line: Int
        let column: Int
        init(_ mark: Mark) { line = mark.line - 1; column = mark.column - 1 }
    }

    static func apply(_ edits: [(Node, String)], to text: String, original: Node) throws -> (String, Node) {
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.components(separatedBy: newline)
        var changes = [Position: (old: String, new: String)]()
        for (node, value) in edits {
            guard let mark = node.mark, let old = node.string, node.anchor == nil else { throw unsafe }
            let position = Position(mark)
            guard changes[position] == nil else { throw unsafe }
            changes[position] = (old, value)
        }
        for (position, change) in changes.sorted(by: { $0.key.column > $1.key.column }) {
            guard lines.indices.contains(position.line), position.column >= 0 else { throw unsafe }
            let line = lines[position.line]
            let scalars = line.unicodeScalars
            guard let start = scalars.index(scalars.startIndex, offsetBy: position.column, limitedBy: scalars.endIndex),
                  start < line.endIndex else { throw unsafe }
            let end: String.Index
            if scalars[start] == "\"" || scalars[start] == "'" {
                let quote = scalars[start]
                var cursor = scalars.index(after: start)
                while cursor < line.endIndex {
                    let character = scalars[cursor]
                    cursor = scalars.index(after: cursor)
                    if character == quote {
                        if quote != "'" || cursor == line.endIndex || scalars[cursor] != "'" { break }
                        cursor = scalars.index(after: cursor)
                    } else if character == "\\" && quote == "\"" && cursor < line.endIndex {
                        cursor = scalars.index(after: cursor)
                    }
                }
                end = cursor
            } else {
                guard scalars[start...].starts(with: change.old.unicodeScalars) else { throw unsafe }
                end = scalars.index(start, offsetBy: change.old.unicodeScalars.count)
            }
            let literal = try JSONEncoder().encode(change.new)
            lines[position.line].replaceSubrange(start..<end, with: String(decoding: literal, as: UTF8.self))
        }
        let result = lines.joined(separator: newline)
        let patched = try SourceYAML.parse(result)
        // Check both keys and values. A YAML alias can otherwise update unrelated fields.
        func matches(_ a: Node, _ b: Node) -> Bool {
            if let left = a.mapping, let right = b.mapping {
                return left.count == right.count && zip(left, right).allSatisfy { x, y in
                    matches(x.key, y.key) && matches(x.value, y.value)
                }
            }
            if let left = a.sequence, let right = b.sequence {
                return left.count == right.count && zip(left, right).allSatisfy(matches)
            }
            if let mark = a.mark, let change = changes.removeValue(forKey: Position(mark)) {
                return a.string == change.old && b.string == change.new
            }
            return a == b
        }
        guard matches(original, patched), changes.isEmpty else { throw unsafe }
        return (result, patched)
    }
}
