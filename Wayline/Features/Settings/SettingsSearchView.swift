import SwiftUI
import WaylineApplication
import WaylineDomain

struct SettingsResults: View {
    @Environment(\.wayline) private var theme
    let hits: [SettingsSearch.Hit]
    let selected: SettingID?
    let pagesOnly: Bool
    let open: (SettingsSearch.Hit) -> Void
    let clear: () -> Void

    var body: some View {
        let inset: CGFloat = 10
        VStack(alignment: .leading, spacing: 6) {
            if hits.isEmpty {
                WaylineEmptyState(title: String(localized: "未找到相关设置", table: "Settings"), size: .compact, actions: {
                    Button("清除搜索", action: clear).buttonStyle(.waylineGhost).controlSize(.small)
                })
            } else {
                Text("\(hits.count) 个结果", tableName: "Settings").font(theme.fonts.caption).foregroundStyle(.secondary)
                    .padding(.leading, 8)
                ScrollViewReader { reader in
                    WaylineScrollView(parentInset: inset) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                                if !pagesOnly && (index == 0 || hits[index - 1].item.category != hit.item.category) {
                                    Text(hit.item.category.localizedTitle).font(theme.fonts.section)
                                        .foregroundStyle(.secondary).padding(.leading, 8).padding(.top, 5)
                                }
                                result(hit).id(hit.id)
                            }
                        }
                    }
                    .onChange(of: selected, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
        }
        .padding(.horizontal, inset).padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func result(_ hit: SettingsSearch.Hit) -> some View {
        Button { open(hit) } label: {
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(pagesOnly ? hit.item.category.localizedTitle : hit.item.title)
                        .font(theme.fonts.secondaryNavigation).fixedSize(horizontal: false, vertical: true)
                    Text(hit.subtitle).font(theme.fonts.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let level = hit.level { DiagnosticIcon(level: level).accessibilityLabel(level.title) }
                if hit.dirty {
                    WaylineStatusDot(.info, size: .compact).accessibilityLabel(String(localized: "该页未保存", table: "Settings"))
                }
            }.padding(8).contentShape(Rectangle())
                .waylineListRow(.comfortable, selected: selected == hit.id, radius: theme.metrics.buttonRadius)
        }.buttonStyle(.waylineRow).accessibilityAddTraits(selected == hit.id ? .isSelected : [])
    }
}
