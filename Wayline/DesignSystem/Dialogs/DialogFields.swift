import SwiftUI

struct DialogField: View {
    let title: String
    @Binding var text: String
    var prompt = ""
    var secret = false
    var multiline = false
    var autofocus = false
    var numeric = false
    var issue: String?

    private var kind: WaylineTextField.Kind {
        if secret { return .secure(revealable: true) }
        if multiline { return .multiline }
        return numeric ? .number : .text
    }

    var body: some View {
        WaylineFormField(title: title) {
            WaylineTextField(title: title, text: $text, prompt: prompt, kind: kind, issue: issue, autofocus: autofocus)
        }
    }
}

struct DialogPicker: View {
    let title: String
    @Binding var selection: String
    let choices: [String]
    var labels: [String: String] = [:]

    var body: some View {
        WaylineFormField(title: title) {
            WaylinePicker(title: title, selection: $selection, choices: choices.map {
                ($0, labels[$0] ?? ($0.isEmpty ? String(localized: "请选择") : $0))
            }, placeholder: labels[selection] ?? (selection.isEmpty ? String(localized: "请选择") : selection))
        }
    }
}

struct DialogModes: View {
    @Binding var code: Bool
    var readOnly = false
    var rule = false
    var compact = false

    private func title(_ yaml: Bool) -> String {
        if compact { return yaml ? "YAML" : String(localized: "表单") }
        if rule { return yaml ? String(localized: "规则文本") : String(localized: "表单") }
        return yaml ? (readOnly ? "YAML" : String(localized: "YAML 编辑")) : String(localized: "常用设置")
    }

    var body: some View {
        WaylineSegments(title: String(localized: "编辑方式"), values: [false, true], selection: $code, label: title) { yaml in
            HStack {
                if yaml { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                Text(title(yaml))
            }
        }
    }
}
