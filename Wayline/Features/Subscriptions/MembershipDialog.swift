import SwiftUI
import WaylineApplication
import WaylineDomain

private enum MembershipViewportKey: EnvironmentKey {
    static let defaultValue = CGSize(width: 920, height: 720)
}

extension EnvironmentValues {
    var membershipViewport: CGSize {
        get { self[MembershipViewportKey.self] }
        set { self[MembershipViewportKey.self] = newValue }
    }
}

/// This editor owns two independent scroll views. Keep the toolbar and actions outside both.
struct MembershipDialog: View {
    let model: OverviewModel
    let document: SourceDocument
    let group: SourceRow
    @Binding var options: MemberSettings
    @Binding var error: String?
    let saving: Bool
    let save: () -> Void

    @Environment(\.wayline) private var theme
    @Environment(\.membershipViewport) private var viewport
    @Environment(\.dismiss) private var dismiss
    @ViewState private var aware = false
    @ViewState private var sources = false
    @ViewState private var adding = false
    @ViewState private var leftQuery = ""
    @ViewState private var rightQuery = ""
    @ViewState private var status = MemberStatus.all
    @ViewState private var category = MemberCategory.all
    @FocusState private var leftFocused: Bool
    @FocusState private var rightFocused: Bool

    private var needsNotice: Bool {
        group.type != "select" && options.additions.contains { $0.hasPrefix("personal:") }
    }

    var body: some View {
        let membership = GroupMembership(document: document, group: group, options: options,
                                         catalogs: model.configurations, personal: model.personal.catalog)
        let enabled = (membership.dynamic || membership.count > 0) && (!needsNotice || aware)
        GeometryReader { geo in
            let narrow = geo.size.width < 680
            let compact = geo.size.height < 560
            VStack(spacing: compact ? theme.metrics.small : theme.metrics.medium) {
                header(narrow: narrow, compact: compact)
                if narrow {
                    WaylineSegments(title: String(localized: "成员面板", table: "Subscriptions"), values: [false, true], selection: $adding) {
                        $0 ? String(localized: "添加成员", table: "Subscriptions") : String(localized: "组内成员（\(membership.count)）", table: "Subscriptions")
                    }.controlSize(.small).padding(.horizontal, theme.metrics.large)
                }
                panels(membership, narrow: narrow)
                if needsNotice {
                    Toggle(String(localized: "允许自动测速和通过所选个人代理转发流量", table: "Subscriptions"), isOn: $aware)
                        .waylineCheckbox().padding(.horizontal, theme.metrics.section)
                }
                DialogFooter(error: error) {
                    footer(membership, enabled: enabled)
                }
            }
            .padding(.vertical, compact ? theme.metrics.small : theme.metrics.large)
            .background {
                Button("查找") {
                    if (narrow && adding) || rightFocused { rightFocused = true }
                    else { leftFocused = true }
                }.keyboardShortcut("f").opacity(0).accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .frame(minWidth: 540, idealWidth: min(theme.metrics.workspaceWidth, max(560, viewport.width - 48)), maxWidth: .infinity,
               minHeight: 440, idealHeight: min(theme.metrics.workspaceHeight, max(450, viewport.height - 24)), maxHeight: .infinity)
        .dialogSurface()
        .disabled(saving)
        .interactiveDismissDisabled()
        .onChange(of: options) { error = nil }
        .onChange(of: options.additions) { aware = false }
        .onChange(of: options.keepOriginal) { status = .all }
    }

    private func header(narrow: Bool, compact: Bool) -> some View {
        let label = model.configurations.first { $0.id == document.id }?.label
        let subtitle = [group.title, GroupSettings.labels[group.type] ?? group.type, label].compactMap { $0 }.joined(separator: "  ·  ")
        let follow = document.local ? String(localized: "沿用配置", table: "Subscriptions") : String(localized: "跟随订阅", table: "Subscriptions")
        let message = options.keepOriginal
            ? (document.local ? String(localized: "沿用组内成员，可排除或额外添加。", table: "Subscriptions") : String(localized: "订阅更新时，保留你的排除和添加设置。", table: "Subscriptions"))
            : String(localized: "只使用指定成员，不自动添加新节点。", table: "Subscriptions")
        return VStack(alignment: .leading, spacing: compact ? 6 : theme.metrics.medium) {
            HStack(spacing: theme.metrics.medium) {
                Image(systemName: "square.stack.3d.up").font(theme.fonts.pageTitle)
                    .accessibilityHidden(true).foregroundStyle(.white).frame(width: 48, height: 48)
                    .background(theme.colors.action.gradient, in: RoundedRectangle(cornerRadius: theme.metrics.groupRadius))
                VStack(alignment: .leading, spacing: 3) {
                    Text("管理成员", tableName: "Subscriptions").font(theme.fonts.dialogTitle).accessibilityAddTraits(.isHeader)
                    Text(verbatim: subtitle).foregroundStyle(theme.colors.muted)
                        .lineLimit(1).truncationMode(.middle).help(subtitle)
                }
                Spacer(minLength: 0)
                Button("恢复默认", systemImage: "arrow.counterclockwise") {
                    options = MemberSettings(type: group.type)
                    leftQuery = ""
                    rightQuery = ""
                    category = .all
                    status = .all
                    adding = false
                    error = nil
                }.buttonStyle(.waylineGhost).fixedSize()
                    .help(String(localized: "清除本组的成员调整，保存后生效", table: "Subscriptions"))
            }
            HStack(spacing: theme.metrics.medium) {
                WaylineSegments(title: String(localized: "成员来源", table: "Subscriptions"), values: [true, false], selection: $options.keepOriginal) {
                    $0 ? follow : String(localized: "自定义成员", table: "Subscriptions")
                }.frame(width: narrow ? 204 : 248)
                Divider().frame(height: 20)
                Text(message).font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if document.local && options.keepOriginal {
                    Spacer(minLength: 0)
                    Button(String(localized: "动态来源", table: "Subscriptions"), systemImage: "slider.horizontal.3") { sources.toggle() }
                        .buttonStyle(.waylineGhost).controlSize(.small).fixedSize()
                        .popover(isPresented: $sources) {
                            WaylineScrollView {
                                VStack(alignment: .leading, spacing: theme.metrics.medium) {
                                    GroupSources(model: model, options: $options)
                                }.padding()
                            }.frame(width: 390, height: options.custom == nil ? 84 : 290)
                        }
                }
            }
        }.padding(.horizontal, theme.metrics.section)
    }

    private func panels(_ membership: GroupMembership, narrow: Bool) -> some View {
        HStack(spacing: 0) {
            if !narrow || !adding {
                SelectedMembers(document: document, personal: model.personal, membership: membership,
                                options: $options, query: $leftQuery, status: $status, focus: $leftFocused)
            }
            if !narrow { Divider() }
            if !narrow || adding {
                AvailableMembers(personal: model.personal, membership: membership, options: options,
                                 query: $rightQuery, category: $category, focus: $rightFocused) { id in
                    membership.add(id, to: &options)
                    status = .all
                    leftQuery = ""
                }
            }
        }
        .waylineCardSurface(.dialogList)
        .padding(.horizontal, theme.metrics.large)
    }

    private func footer(_ membership: GroupMembership, enabled: Bool) -> some View {
        HStack(spacing: theme.metrics.medium) {
            Group {
                if membership.dynamic {
                    Text("已指定 \(membership.count) 个，另有动态来源", tableName: "Subscriptions")
                } else if membership.count == 0 {
                    Text("请至少添加一个成员", tableName: "Subscriptions").foregroundStyle(theme.colors.warning)
                } else {
                    Text("共 \(membership.count) 个成员", tableName: "Subscriptions")
                }
            }.font(theme.fonts.label)
            if membership.count > 0 && !membership.dynamic {
                Divider().frame(height: 18)
                Text("新增 \(options.additions.count) 个 · 排除 \(membership.excluded.count) 个", tableName: "Subscriptions")
                    .foregroundStyle(theme.colors.muted)
            }
            Spacer(minLength: 0)
            DialogActions(busy: saving, enabled: enabled, shortcut: .submitAndSave,
                          cancel: { dismiss() }, primary: String(localized: "保存"), submit: save)
        }.controlSize(.large).padding(.horizontal, theme.metrics.section)
    }
}
