import SwiftUI

struct SubscriptionYAML: View {
    let text: String
    @Binding var query: String
    var focus: FocusState<Bool>.Binding
    @ViewState private var match: NSRange?
    @ViewState private var number = 0
    @ViewState private var count = 0

    var body: some View {
        VStack(spacing: 10) {
            WaylineNotice(String(localized: "原始 YAML 可能包含凭据，请勿公开分享。", table: "Subscriptions"))
            HStack {
                WaylineSearchField(title: String(localized: "查找"), query: $query, focus: focus)
                    .onSubmit { move(1) }
                if !query.isEmpty { Text(verbatim: "\(number) / \(count)").monospacedDigit() }
                Group {
                    Button(String(localized: "上一处", table: "Subscriptions"), systemImage: "chevron.up") { move(-1) }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                    Button(String(localized: "下一处", table: "Subscriptions"), systemImage: "chevron.down") { move(1) }
                        .keyboardShortcut("g")
                }.labelStyle(.iconOnly).buttonStyle(.waylineIcon).disabled(count < 2)
                WaylineCopyButton(title: String(localized: "复制 YAML", table: "Subscriptions")) { text }
                    .buttonStyle(.waylineSecondary)
            }
            YAMLTextView(text: .constant(text), editable: false, highlightedMatch: match)
        }
        .background { Button("查找") { focus.wrappedValue = true }.keyboardShortcut("f").hidden() }
        .task(id: query) {
            count = 0; match = nil; number = 0
            guard !query.isEmpty else { return }
            let result = await Self.matches(query, in: text)
            guard !Task.isCancelled else { return }
            count = result
            move(1)
        }
    }

    private nonisolated static func matches(_ query: String, in text: String) async -> Int {
        let pattern = try? NSRegularExpression(pattern: query, options: [.caseInsensitive, .ignoreMetacharacters])
        return pattern?.numberOfMatches(in: text, range: NSRange(location: 0, length: text.utf16.count)) ?? 0
    }

    private func move(_ direction: Int) {
        guard count > 0, let pattern = try? NSRegularExpression(pattern: query, options: [.caseInsensitive, .ignoreMetacharacters]) else { return }
        let next = (number + direction - 1 + count) % count + 1
        let start = next > number ? match.map(NSMaxRange) ?? 0 : 0
        var remaining = next > number ? next - number : next
        pattern.enumerateMatches(in: text, range: NSRange(location: start, length: text.utf16.count - start)) { result, _, stop in
            remaining -= 1
            if remaining == 0 {
                match = result?.range
                number = next
                stop.pointee = true
            }
        }
    }
}
