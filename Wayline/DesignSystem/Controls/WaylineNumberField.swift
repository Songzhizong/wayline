import SwiftUI

/// Text drafts stay with the caller, including partial input and invalid values.
struct WaylineNumberField: View {
    @Environment(\.wayline) private var theme
    let title: String
    @Binding var text: String
    let bounds: ClosedRange<Int>
    var unit = ""
    var step = 1
    var fallback: Int?
    var prompt = ""
    var issue: String?
    var stepped: () -> Void = {}

    static func adjacent(_ value: Int, in bounds: ClosedRange<Int>, by delta: Int) -> Int {
        let (result, overflow) = value.addingReportingOverflow(delta)
        if overflow { return delta > 0 ? bounds.upperBound : bounds.lowerBound }
        return min(bounds.upperBound, max(bounds.lowerBound, result))
    }

    var body: some View {
        let number = Int(text)
        let current = number ?? fallback ?? bounds.lowerBound
        let valid = number.map(bounds.contains) == true
        let range = String(localized: "范围 \(bounds.lowerBound)–\(bounds.upperBound) \(unit)")
        HStack(spacing: theme.metrics.small) {
            WaylineTextField(title: title, text: $text, prompt: prompt, kind: .number,
                             size: .compact, issue: valid ? issue : range)
                .frame(width: theme.metrics.shortNumberWidth)
            if !unit.isEmpty { Text(unit).frame(minWidth: 28, alignment: .leading) }
            Stepper(title, onIncrement: current >= bounds.upperBound ? nil : { change(current, step) },
                    onDecrement: current <= bounds.lowerBound ? nil : { change(current, -step) })
                .labelsHidden().accessibilityValue("\(current) \(unit)")
        }.help(valid && issue == nil ? range : "")
    }

    private func change(_ current: Int, _ delta: Int) {
        text = String(Self.adjacent(current, in: bounds, by: delta))
        stepped()
    }
}

extension Binding where Value == Int {
    /// Positive integer drafts reserve zero for an empty field.
    @MainActor var waylineDigits: Binding<String> {
        Binding<String>(get: { wrappedValue == 0 ? "" : String(wrappedValue) }, set: { text in
            if text.isEmpty { wrappedValue = 0 }
            else if text.count <= 5, text.allSatisfy(\.isNumber), let number = Int(text) {
                wrappedValue = number
            }
        })
    }
}

/// For settings that write immediately, never persist an intermediate keystroke.
struct WaylineCommittedNumber: View {
    let title: String
    @Binding var value: Int
    let bounds: ClosedRange<Int>
    let unit: String
    @ViewState private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        WaylineNumberField(title: title, text: Binding(get: { draft ?? String(value) },
            set: { if $0.count <= 5 && $0.allSatisfy(\.isNumber) { draft = $0 } }),
            bounds: bounds, unit: unit, stepped: commit)
            .focused($focused)
            .onSubmit { commit(); focused = false }
            .onChange(of: focused) { if !focused { commit() } }
            .onChange(of: value) { draft = nil }
    }

    private func commit() {
        defer { draft = nil }
        guard let draft, let next = Int(draft), bounds.contains(next), next != value else { return }
        value = next
    }
}
