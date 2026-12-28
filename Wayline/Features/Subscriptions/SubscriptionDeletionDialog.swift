import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionDeletionDialog: View {
    @Environment(\.wayline) private var theme
    @Environment(OverviewModel.self) private var model
    let item: Subscription
    let store: SubscriptionStore
    let close: () -> Void
    @ViewState private var confirmed = [SubscriptionImpact.Step]()
    @ViewState private var failure: String?
    @ViewState private var filter: SubscriptionNodeFilter?
    @ViewState private var browsing = false
    @ViewState private var kind = ResourceKind.nodes

    private var warning: String {
        if item.isLocal {
            return String(localized: "本地副本、覆写和更新记录将被删除，原文件不受影响。此操作无法撤销。", table: "Subscriptions")
        }
        return String(localized: "订阅地址、本地副本、覆写和更新记录将被删除。此操作无法撤销。", table: "Subscriptions")
    }

    var body: some View {
        let rows = store.removalReferences(for: item.id)
        let favorites = rows.filter { $0.kind == .favorite && !$0.name.isEmpty }
        let reason = store.removalReason(for: item.id)
        let available = reason == nil && model.nodes.ready
        let type = item.isLocal ? String(localized: "本地文件") : String(localized: "在线订阅", table: "Subscriptions")
        FrostDialog(size: .standard, title: String(localized: "删除订阅？", table: "Subscriptions"),
                    subtitle: store.displayLabel(for: item) + " · " + type, symbol: "trash",
                    error: failure, destructive: true, enabled: available && confirmed == rows,
                    cancel: close, primary: String(localized: "删除订阅", table: "Subscriptions"), submit: {
            guard model.nodes.ready, confirmed == rows else { return }
            store.remove(item.id, retaining: confirmed)
            if store.items.contains(where: { $0.id == item.id }) { failure = store.errorMessage }
            else { close() }
        }) {
            WaylineNotice(warning)
            if let reason { WaylineNotice(reason, kind: .error) }
            if !model.nodes.ready {
                if model.nodes.errorMessage != nil {
                    WaylineNotice(String(localized: "无法重新读取收藏。", table: "Nodes"), kind: .error) {
                        Button("重新读取") { Task { await model.nodes.load() } }
                    }
                } else {
                    WaylineLoadingState(String(localized: "正在读取收藏…", table: "Subscriptions"), style: .local)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("受影响的个人引用", tableName: "Subscriptions").font(theme.fonts.section)
                    WaylineCountBadge(rows.count, size: .compact)
                    Spacer()
                    if !favorites.isEmpty {
                        Button(String(localized: "查看收藏 ›", table: "Subscriptions")) { browse(favorites) }
                            .buttonStyle(.waylineGhost)
                    }
                }
                if !rows.isEmpty {
                    DialogSection {
                        ForEach(rows, id: \.id) { step in
                            if step.id != rows.first?.id { DialogDivider() }
                            reference(step)
                        }
                    }
                }
            }
            WaylineNotice(rows.isEmpty || !available ?
                          String(localized: "不会删除个人配置。", table: "Subscriptions") :
                          String(localized: "不会删除个人配置。失效的引用会保留，供稍后修复。", table: "Subscriptions"),
                          kind: .info, title: String(localized: "保留个人配置", table: "Subscriptions"))
            if available && !rows.isEmpty {
                Toggle(String(localized: "我确认删除此订阅，并保留失效引用", table: "Subscriptions"),
                       isOn: Binding(get: { confirmed == rows }, set: { confirmed = $0 ? rows : [] }))
                    .toggleStyle(.checkbox)
            }
        }
        .onChange(of: rows) { confirmed = []; failure = nil }
        .onChange(of: reason) { confirmed = []; failure = nil }
        .onChange(of: item.cacheID) { confirmed = [] }
        .sheet(isPresented: $browsing) {
            VStack {
                DialogHeader(size: .editor, title: String(localized: "收藏节点", table: "Subscriptions"),
                             subtitle: store.displayLabel(for: item), symbol: "star.fill", destructive: false)
                SubscriptionOriginal(item: item, store: store, kind: $kind, nodeFilter: $filter)
                Divider()
                HStack {
                    Spacer()
                    Button("完成") { browsing = false }.buttonStyle(.waylinePrimary).keyboardShortcut(.cancelAction)
                }
            }.padding(20).frame(width: 800, height: 570).dialogSurface()
        }
    }

    private func browse(_ rows: [SubscriptionImpact.Step]) {
        kind = .nodes
        filter = .init(title: rows.count == 1 ? rows[0].name : String(localized: "收藏节点", table: "Subscriptions"),
                       ids: Set(rows.map { String($0.id.dropFirst("favorite:".count)) }))
        browsing = true
    }

    private func reference(_ step: SubscriptionImpact.Step) -> some View {
        let favorite = step.kind == .favorite
        let title = step.kind?.title ?? ""
        return HStack(spacing: 8) {
            Image(systemName: step.kind?.symbol ?? "link")
                .foregroundStyle(favorite ? Color.yellow : theme.colors.accent).frame(width: 20)
            Text(step.name.isEmpty ? title : step.name).lineLimit(2).truncationMode(.middle).help(step.name)
                .frame(maxWidth: .infinity, alignment: .leading)
            if favorite {
                Text("收藏引用将失效", tableName: "Subscriptions")
                    .foregroundStyle(theme.colors.muted).font(theme.fonts.compactBody)
                Spacer(minLength: 0)
                if step.name.isEmpty {
                    SubscriptionReferenceAction(step: step, favorite: String(step.id.dropFirst("favorite:".count)))
                } else {
                    Button(String(localized: "定位节点 ›", table: "Subscriptions")) { browse([step]) }
                        .buttonStyle(.waylineGhost)
                }
            } else {
                if !step.name.isEmpty { Text(title).foregroundStyle(theme.colors.muted).font(theme.fonts.compactBody) }
                if step.kind != .global || (step.owner?.uuidString ?? "") == model.profile {
                    SubscriptionReferenceAction(step: step)
                }
            }
        }
    }
}
