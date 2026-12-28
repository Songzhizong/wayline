import SwiftUI
import WaylineDomain

/// A numbered projection of the retained fields, never a read of the live YAML.
/// Missing lines advance the counter so that filtering preserves positions.
struct SubscriptionFragment {
    struct Line {
        let number: Int?
        let text: String
        let changed: Bool
    }
    struct Pair {
        let left: Line?
        let right: Line?
    }

    private(set) var lines = [Pair]()

    init(_ item: SubscriptionChange.Item, kind: ResourceKind, changedOnly: Bool) {
        let both = item.before != nil && item.after != nil
        var left = 1, right = 1
        func pair(_ a: String?, _ b: String?, changed: Bool, keep: Bool = false) {
            let l = a.map { Line(number: left, text: $0, changed: changed) }
            let r = b.map { Line(number: right, text: $0, changed: changed) }
            if l != nil { left += 1 }
            if r != nil { right += 1 }
            if keep || !changedOnly || changed {
                lines.append(.init(left: l, right: r))
            }
        }
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        if kind == .rules {
            func rule(old: Bool) -> String? {
                guard (old ? item.before : item.after) != nil else { return nil }
                let parts = ["type", "match", "target"].compactMap { key -> String? in
                    let f = item.fields.first { $0.name == key }
                    return old ? f?.before : f?.after
                }.filter { !$0.isEmpty }
                return "- " + quote(parts.joined(separator: ","))
            }
            left = item.before ?? 1
            right = item.after ?? 1
            if !changedOnly, let prev = item.context?.first, prev.before != nil || prev.after != nil {
                if prev.before != nil { left -= 1 }
                if prev.after != nil { right -= 1 }
                pair(prev.before.map { "- " + quote($0) }, prev.after.map { "- " + quote($0) }, changed: false)
            }
            pair(rule(old: true), rule(old: false), changed: true)
            if !changedOnly, let next = item.context?.last, next.before != nil || next.after != nil {
                pair(next.before.map { "- " + quote($0) }, next.after.map { "- " + quote($0) }, changed: false)
            }
            return
        }
        let title = kind.isProvider ? quote(item.name) + ":" : "name: " + quote(item.name)
        let indent = kind.isProvider ? "  " : ""
        pair(item.before.map { _ in title }, item.after.map { _ in title }, changed: !both, keep: true)
        for field in item.fields {
            let key = field.name
            if key == "payload ±" {
                pair(item.before == nil ? nil : field.before.map { indent + "# " + $0 },
                     item.after == nil ? nil : field.after.map { indent + "# " + $0 }, changed: true)
                continue
            }
            if key.contains(" ") { continue } // Legacy summaries are not YAML keys.
            let list = item.memberships?.first { $0.key == key }
            let sequence = ["proxies", "use", "payload"].contains(key)
            func scalar(_ value: String) -> String {
                let prefix = indent + key + ":"
                if sequence, let count = Int(value) { return prefix + (count == 0 ? " []" : "") }
                if key == "…" { return indent + "# …" }
                return prefix + " " + (Int(value) != nil || Bool(value) != nil ? value : quote(value))
            }
            pair(field.before.map(scalar), field.after.map(scalar), changed: field.changed && list == nil,
                 keep: ["type", "url", "server"].contains(key) || (list != nil && field.changed))
            guard sequence else { continue }
            func members(old: Bool, start: inout Int) -> [Line] {
                let count = Int((old ? field.before : field.after) ?? "") ?? 0
                let edits = (list?.edits ?? []).compactMap { edit -> (Int, String)? in
                    guard let position = old ? edit.before : edit.after else { return nil }
                    return (position, edit.name)
                }.sorted { $0.0 < $1.0 }
                var part = [Line]()
                func omit(_ n: Int) {
                    guard n > 0 else { return }
                    if field.changed || !changedOnly {
                        part.append(Line(number: nil, text: String(localized: "省略 \(n) 项", table: "Subscriptions"), changed: false))
                    }
                    start += n
                }
                var previous = 0
                for (position, name) in edits {
                    omit(position - previous - 1)
                    part.append(Line(number: start, text: indent + "  - " + quote(name), changed: true))
                    start += 1
                    previous = position
                }
                omit(count - previous)
                return part
            }
            let a = members(old: true, start: &left), b = members(old: false, start: &right)
            for i in 0..<max(a.count, b.count) {
                lines.append(.init(left: i < a.count ? a[i] : nil, right: i < b.count ? b[i] : nil))
            }
        }
    }
}

struct SubscriptionYAMLDifference: View {
    @Environment(\.wayline) private var theme
    let item: SubscriptionChange.Item
    let kind: ResourceKind
    let changedOnly: Bool

    var body: some View {
        let rows = SubscriptionFragment(item, kind: kind, changedOnly: changedOnly).lines
        VStack(spacing: 0) {
            HStack {
                if item.before != nil { header(old: true) }
                if item.after != nil { header(old: false) }
            }.padding(.vertical, 8).background(theme.colors.muted.opacity(0.08))
            ForEach(rows.indices, id: \.self) { i in
                HStack(alignment: .top, spacing: 0) {
                    if item.before != nil { line(rows[i].left, old: true) }
                    if item.before != nil && item.after != nil { Divider() }
                    if item.after != nil { line(rows[i].right, old: false) }
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(theme.colors.muted.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.colors.muted.opacity(0.18)))
        .textSelection(.enabled)
    }

    private func header(old: Bool) -> some View {
        HStack {
            Text(old ? String(localized: "更新前", table: "Subscriptions") : String(localized: "更新后", table: "Subscriptions"))
            Spacer()
            if let field = item.fields.first(where: { $0.name == "proxies" || $0.name == "payload" }),
               let count = old ? field.before : field.after {
                Text(field.label + " " + count).foregroundStyle(theme.colors.muted)
            }
        }.font(theme.fonts.label).padding(.horizontal, 12).frame(maxWidth: .infinity)
    }

    private func code(_ line: SubscriptionFragment.Line?) -> Text {
        guard let line else { return Text(verbatim: " ") }
        let text = line.text
        guard line.number != nil else { return Text(verbatim: text).foregroundColor(theme.colors.muted) }
        let key = text.prefix { $0.isLetter || $0 == "-" || $0 == " " }
        guard text.dropFirst(key.count).first == ":" else { return Text(verbatim: text) }
        return Text(verbatim: String(key)).foregroundColor(theme.colors.accent) +
            Text(verbatim: String(text.dropFirst(key.count)))
    }

    private func line(_ value: SubscriptionFragment.Line?, old: Bool) -> some View {
        let color: Color = old ? .red : .green
        let marked = value?.changed == true
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(value?.number.map(String.init) ?? "").foregroundStyle(theme.colors.muted).frame(width: 40, alignment: .trailing)
            Text(marked ? (old ? "−" : "+") : " ").foregroundStyle(color).bold()
            code(value).foregroundStyle(theme.colors.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(.body, design: .monospaced)).padding(.vertical, 4).padding(.trailing, 6)
        .background(marked ? color.opacity(0.12) : .clear)
    }
}
