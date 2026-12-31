import SwiftUI
import WaylineDomain

struct GroupTargetField: View {
    @Binding var address: String
    @Binding var follows: Bool
    @FocusState private var editing: Bool

    private var global: String { String(localized: "跟随全局设置", table: "Proxies") }
    private var title: String { String(localized: "测速目标", table: "Proxies") }
    private var preset: ServiceTarget? { ServiceTarget.presets.first { $0.address == address } }

    var body: some View {
        WaylineFormField(title: title) {
            WaylineField(focused: editing, issue: !address.isEmpty && !ServiceTarget(title, address).valid
                         ? String(localized: "请填写 HTTP 或 HTTPS 地址，不含账号、密码或片段。", table: "Proxies") : nil) {
                if let logo = BrandLogo(BrandIcon.lookup(address: address)) {
                    logo.frame(width: 17, height: 17).accessibilityHidden(true)
                } else {
                    Image(systemName: address.isEmpty ? "globe" : "link").foregroundStyle(.secondary)
                }
                let fallback = follows ? global : String(localized: "内核默认")
                let text = Binding<String>(get: {
                    editing ? address : preset?.name ?? (address.isEmpty ? fallback : address)
                }, set: { value in
                    address = value.trimmingCharacters(in: .whitespacesAndNewlines)
                })
                TextField(title, text: text, prompt: Text(verbatim: fallback))
                    .focused($editing).onSubmit { editing = false }
                Menu {
                    Button(global) { follows = true; address = ""; editing = false }
                    Divider()
                    ForEach(ServiceTarget.presets) { target in
                        Button(target.name) { address = target.address; editing = false }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(title)
            }
        }
    }
}
