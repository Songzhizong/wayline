import SwiftUI
import UniformTypeIdentifiers
import WaylineApplication
import WaylineDomain

struct SubscriptionReplacementDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    @FocusState private var focused: Bool
    let store: SubscriptionStore
    let source: Subscription
    @ViewState private var action: SubscriptionReplacement?
    @ViewState private var address = ""
    @ViewState private var preview: SubscriptionPreview?
    @ViewState private var failure: String?
    @ViewState private var submitting = false
    @ViewState private var checking = false
    @ViewState private var choosing = false
    @ViewState private var pause = false
    @ViewState private var review: SubscriptionReview?
    @ViewState private var request = UUID()

    init(store: SubscriptionStore, source: Subscription, action: SubscriptionReplacement?) {
        self.store = store
        self.source = source
        _action = State(initialValue: action)
        _pause = State(initialValue: source.automatic && !source.isLocal)
    }

    private var restoring: Bool { action == .restore }
    private var pending: Bool { action != nil && preview == nil && failure == nil }
    private var blocked: Bool { preview?.blocked != nil || (action != nil && preview == nil && failure != nil) }
    private var title: String {
        if restoring {
            return blocked ? String(localized: "无法恢复上一版本", table: "Subscriptions") :
                String(localized: "恢复上一版本", table: "Subscriptions")
        }
        return source.isLocal ? String(localized: "替换本地文件", table: "Subscriptions") :
            String(localized: "替换订阅地址", table: "Subscriptions")
    }

    private var primary: String? {
        if action == nil { return String(localized: "下一步", table: "Subscriptions") }
        if pending || blocked { return nil }
        if !restoring { return String(localized: "确认替换", table: "Subscriptions") }
        return pause ? String(localized: "恢复并暂停自动更新", table: "Subscriptions") :
            String(localized: "恢复上一版本", table: "Subscriptions")
    }

    private var back: AnyView? {
        guard !source.isLocal, !restoring, action != nil else { return nil }
        return AnyView(Button(String(localized: "上一步", table: "Subscriptions"), systemImage: "chevron.left") {
            start(nil)
        }.buttonStyle(.waylineGhost).keyboardShortcut("["))
    }

    var body: some View {
        FrostDialog(size: .standard, title: title,
                    subtitle: preview == nil || restoring ? source.name :
                        source.name + " · " + String(localized: "影响预览", table: "Subscriptions"),
                    symbol: restoring ? "clock.arrow.circlepath" : source.isLocal ? "doc" : "link",
                    tint: theme.colors.accent, leadingAction: back, error: preview != nil ? failure : nil, busy: submitting || checking,
                    destructive: preview != nil && !blocked, enabled: action != nil || subscriptionURL(address) != nil,
                    cancelTitle: blocked ? String(localized: "关闭") : String(localized: "取消"),
                    cancel: { dismiss() }, primary: primary, submit: submit) {
            if action == nil { addressForm }
            else if pending {
                WaylineLoadingState(String(localized: "正在校验并分析影响…", table: "Subscriptions"), style: .local)
            } else {
                if restoring { versions }
                if case .file(let file) = action { files(file) }
                if let error = preview?.blocked ?? (preview == nil ? failure : nil) {
                    if restoring {
                        WaylineNotice(String(localized: "无法与当前个人配置安全合并", table: "Subscriptions") + "\n" + error)
                    } else { WaylineNotice(error, kind: .error) }
                }
                if let preview {
                    if !restoring, let warning = preview.mergeWarning {
                        WaylineNotice(String(localized: "替换后将暂停合并，保留当前覆写。", table: "Subscriptions") + " " + warning)
                    }
                    impacts(preview)
                    if !restoring { resources(preview) }
                }
                notice
                if restoring && !blocked && !source.isLocal && source.automatic {
                    VStack(alignment: .leading, spacing: 5) {
                        Toggle(String(localized: "同时暂停自动更新", table: "Subscriptions"), isOn: $pause)
                            .toggleStyle(.checkbox).font(theme.fonts.label)
                        Text(pause ? String(localized: "仍可手动更新，也可在订阅概览中重新开启自动更新。", table: "Subscriptions") :
                                String(localized: "下次自动更新可能覆盖恢复的内容。", table: "Subscriptions"))
                            .font(theme.fonts.caption).foregroundStyle(pause ? theme.colors.muted : theme.colors.warning)
                            .padding(.leading, 20)
                    }
                }
            }
        }
        .task(id: request) {
            guard let action else { focused = true; return }
            do {
                let result = try await store.preview(action, for: source)
                if !Task.isCancelled { preview = result }
            } catch {
                if !Task.isCancelled { failure = sourceMessage(error) }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.yaml]) { result in
            switch result {
            case .success(let url): start(.file(url))
            case .failure: failure = Subscription.Failure.fileRead.message
            }
        }
        .sheet(item: $review, onDismiss: recheck) { request in
            if let change = request.event.change {
                SubscriptionReviewDialog(source: source, request: request, change: change, index: nil)
            }
        }
    }

    private func start(_ next: SubscriptionReplacement?) {
        action = next
        preview = nil
        failure = nil
        request = UUID()
    }

    private func recheck() {
        guard let preview, !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            do { self.preview = try await store.recheck(preview) }
            catch { self.preview = nil; failure = sourceMessage(error) }
        }
    }

    private func submit() {
        if action == nil, let url = subscriptionURL(address) { start(.address(url)); return }
        guard let preview, !blocked, !submitting else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try await store.confirm(preview, pauseAutomatic: pause)
                dismiss()
            } catch {
                failure = sourceMessage(error)
                recheck()
            }
        }
    }

    @ViewBuilder private var addressForm: some View {
        DialogSection {
            WaylineFormField(title: String(localized: "原订阅地址", table: "Subscriptions")) {
                WaylineField(symbol: "lock", focused: false) {
                    Text(verbatim: "••••••••••••••").frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            WaylineFormField(title: String(localized: "新订阅地址", table: "Subscriptions")) {
                WaylineField(symbol: "link", focused: focused,
                             issue: !address.isEmpty && subscriptionURL(address) == nil ?
                                String(localized: "请输入有效的 HTTP 或 HTTPS 订阅链接。", table: "Subscriptions") : nil) {
                    TextField(String(localized: "粘贴订阅链接", table: "Subscriptions"), text: $address).focused($focused)
                    PasteSubscriptionLink(text: $address) { focused = true }
                }
            }
            if let url = subscriptionURL(address) {
                if url.scheme?.lowercased() == "http" {
                    WaylineNotice(String(localized: "HTTP 会明文传输链接和配置，建议使用 HTTPS。", table: "Subscriptions"))
                }
                Label(String(localized: "格式正确，下一步下载并校验，确认后才会替换。", table: "Subscriptions"),
                      systemImage: "checkmark.circle.fill").foregroundStyle(theme.colors.success)
            }
        }
        WaylineNotice(String(localized: "保留当前订阅的名称、设置和更新记录，不会新建订阅。", table: "Subscriptions"), kind: .info)
    }

    private func files(_ url: URL) -> some View {
        WaylineCard {
            HStack(spacing: 12) {
                file(String(localized: "当前文件", table: "Subscriptions"), source.localFilename ?? source.name, source.sizeKB)
                Image(systemName: "arrow.right").foregroundStyle(theme.colors.accent)
                file(String(localized: "新文件", table: "Subscriptions"), url.lastPathComponent, preview?.event.sizeKB)
                Divider()
                VStack {
                    Button(String(localized: "重新选择…", table: "Subscriptions")) { choosing = true }
                        .buttonStyle(.waylineSecondary)
                    if preview != nil {
                        Label(String(localized: "校验通过", table: "Subscriptions"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(theme.colors.success).font(theme.fonts.caption)
                    }
                }.fixedSize()
            }
        }
    }

    private func file(_ title: String, _ name: String, _ size: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(theme.colors.muted)
            Text(verbatim: name).font(theme.fonts.label).lineLimit(2).truncationMode(.middle).help(name)
            if let size { Text(verbatim: "\(size) KB").font(theme.fonts.caption) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var versions: some View {
        WaylineCard {
            HStack {
                version(String(localized: "当前版本", table: "Subscriptions"), source.versionDate ?? source.currentEvent?.date)
                Image(systemName: "arrow.right").foregroundStyle(theme.colors.accent)
                version(blocked ? String(localized: "目标版本", table: "Subscriptions") :
                            String(localized: "恢复至", table: "Subscriptions"), source.previousVersion?.date)
                    .foregroundStyle(blocked ? theme.colors.ink : theme.colors.accent)
            }
            if !blocked, let preview, let change = preview.change {
                theme.listDivider
                if let part = change.sections.first(where: { $0.total > 0 }) {
                    HStack(spacing: 10) {
                        Image(systemName: part.kind.symbol).foregroundStyle(part.kind.tint)
                        Text(part.kind.itemTitle).font(theme.fonts.label)
                        Text(part.before.formatted() + " → " + part.after.formatted()).monospacedDigit()
                        ForEach([SubscriptionChange.Action.added, .removed], id: \.self) { action in
                            if let count = part.counts[action] {
                                Text(action.title + " " + count.formatted()).foregroundStyle(action.color)
                            }
                        }
                        Spacer(minLength: 0)
                        Button(String(localized: "查看全部变更", table: "Subscriptions")) {
                            review = .init(event: preview.event, preview: true)
                        }.buttonStyle(.waylineGhost)
                    }
                } else if change.otherChanged { Text(change.settingsSummary) }
            }
        }
    }

    private func version(_ label: String, _ date: Date?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
            Text(date?.formatted(date: .abbreviated, time: .shortened) ?? "—").font(theme.fonts.cardTitle)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func impacts(_ result: SubscriptionPreview) -> some View {
        let all = result.change?.impacts ?? []
        let direct = blocked ? result.dependencies : []
        let ids = Set(direct.map(\.id))
        let items = all.filter { !ids.contains($0.id) }
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        HStack {
            if blocked { Text("受影响的个人配置", tableName: "Subscriptions").font(theme.fonts.cardTitle) }
            else {
                Text(restoring ? String(localized: "恢复影响预览", table: "Subscriptions") :
                        String(localized: "个人配置影响", table: "Subscriptions")).font(theme.fonts.cardTitle)
            }
            WaylineCountBadge(items.count + direct.count)
            Spacer()
            Text("基于当前个人配置", tableName: "Subscriptions").font(theme.fonts.caption).foregroundStyle(theme.colors.muted)
        }
        if result.change?.unverified == true || (result.change == nil && result.event.result != .unchanged && source.cacheID != nil) {
            WaylineNotice(String(localized: "部分明细不可用，请核对当前配置。", table: "Subscriptions"))
        } else if items.isEmpty && !blocked && result.mergeWarning == nil {
            Label(String(localized: "未发现受影响的个人配置", table: "Subscriptions"), systemImage: "checkmark.circle")
                .foregroundStyle(theme.colors.success)
        }
        if !direct.isEmpty {
            Text("仍在引用待移除资源的对象", tableName: "Subscriptions").font(theme.fonts.label)
            WaylineCard {
                ForEach(direct, id: \.id) { step in
                    if let impact = byID[step.id] {
                        previewRow(impact, result)
                    } else {
                        HStack {
                            Label(step.name, systemImage: step.kind?.symbol ?? "link")
                            Spacer()
                            SubscriptionReferenceAction(step: step, onReturn: recheck)
                        }
                    }
                }
            }
        }
        if !items.isEmpty {
            WaylineCard {
                if restoring && !blocked {
                    impactGroup(items.filter { $0.reason == .restored }, String(localized: "预计恢复", table: "Subscriptions"), result)
                    impactGroup(items.filter { $0.severity != .information }, String(localized: "新增影响", table: "Subscriptions"), result)
                    impactGroup(items.filter { $0.severity == .information && $0.reason != .restored },
                                SubscriptionImpact.Severity.information.title, result)
                } else {
                    ForEach(items.prefix(4)) { impact in
                        if impact.id != items.first?.id { theme.listDivider }
                        previewRow(impact, result)
                    }
                }
                if items.count > 4 {
                    Button(String(localized: "查看全部影响", table: "Subscriptions")) {
                        review = .init(event: result.event, impacts: true, preview: true)
                    }.buttonStyle(.waylineGhost)
                }
            }
        }
        if result.droppedLinks > 0 {
            WaylineNotice(String(localized: "\(result.droppedLinks) 项成员调整或规则关联无法沿用，请核对新文件中的名称和类型。", table: "Subscriptions"))
            ForEach(Array(result.lostAssociations.enumerated()), id: \.offset) { _, link in
                let label = switch link.kind {
                case .group: SubscriptionImpact.Kind.membership.title
                case .target: String(localized: "规则目标", table: "Subscriptions")
                case .ruleSet: ResourceKind.ruleProviders.itemTitle
                }
                WaylineInfoRow(label, value: link.name)
            }
        }
    }

    @ViewBuilder private func impactGroup(_ items: [SubscriptionImpact], _ title: String, _ result: SubscriptionPreview) -> some View {
        if !items.isEmpty {
            let counts = Dictionary(grouping: items, by: { $0.subject.kind })
            HStack {
                Text(title).font(theme.fonts.label)
                WaylineCountBadge(items.count)
                Text(SubscriptionImpact.Kind.allCases.compactMap { kind in
                    counts[kind].map { kind.title + " " + $0.count.formatted() }
                }.joined(separator: " · ")).font(theme.fonts.caption)
            }
            ForEach(items.prefix(4)) { previewRow($0, result) }
        }
    }

    private func previewRow(_ impact: SubscriptionImpact, _ result: SubscriptionPreview) -> some View {
        HStack {
            Button {
                review = .init(event: result.event, impacts: true, selected: impact.id, preview: true)
            } label: {
                impactRow(impact)
            }.buttonStyle(.waylineRow)
            SubscriptionReferenceAction(step: impact.subject, onReturn: recheck)
        }
    }

    private func impactRow(_ impact: SubscriptionImpact) -> some View {
        let recovered = impact.reason == .restored
        let level = recovered ? String(localized: "预计恢复", table: "Subscriptions") :
            restoring && impact.severity != .information ? String(localized: "新增影响", table: "Subscriptions") : impact.severity.title
        return HStack(spacing: 10) {
            if restoring || blocked {
                Image(systemName: recovered ? "checkmark.circle.fill" : impact.severity.symbol)
                    .foregroundStyle(recovered ? theme.colors.success : impact.severity.color)
                    .accessibilityLabel(level)
            } else {
                Label(level, systemImage: impact.severity.symbol)
                    .foregroundStyle(impact.severity.color).font(theme.fonts.label)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(impact.title).font(theme.fonts.label).lineLimit(1)
                Text(impact.prediction).font(theme.fonts.caption).foregroundStyle(theme.colors.muted).lineLimit(2)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(theme.colors.accent)
        }.frame(minHeight: 36).contentShape(Rectangle())
    }

    @ViewBuilder private func resources(_ result: SubscriptionPreview) -> some View {
        if let change = result.change, change.changed {
            HStack {
                Text("资源变化", tableName: "Subscriptions").font(theme.fonts.cardTitle)
                Spacer()
                if change.count > 0 {
                    Button(String(localized: "查看全部变更", table: "Subscriptions")) {
                        review = .init(event: result.event, preview: true)
                    }.buttonStyle(.waylineGhost)
                }
            }
            if change.count > 0 {
                WaylineCard {
                    ForEach(change.sections.filter { $0.total > 0 }) { part in
                        Button {
                            review = .init(event: result.event, kind: part.kind, preview: true)
                        } label: {
                            HStack {
                                Image(systemName: part.kind.symbol).foregroundStyle(part.kind.tint)
                                Text(part.kind.itemTitle).font(theme.fonts.label)
                                Text(part.before.formatted() + " → " + part.after.formatted()).monospacedDigit()
                                Spacer()
                                ForEach(SubscriptionChange.Action.allCases, id: \.self) { action in
                                    if let number = part.counts[action], number > 0 {
                                        Text(action.title + " " + number.formatted()).foregroundStyle(action.color)
                                    }
                                }
                            }.frame(minHeight: 24).contentShape(Rectangle())
                        }.buttonStyle(.waylineRow)
                    }
                }
            }
            if change.otherChanged { Text(change.settingsSummary) }
        } else if result.event.result == .unchanged || result.change != nil {
            Text("资源无变化", tableName: "Subscriptions").foregroundStyle(theme.colors.muted)
        }
    }

    @ViewBuilder private var notice: some View {
        if blocked {
            WaylineNotice(String(localized: "已保留当前版本。来源、个人配置和自动更新设置均未更改。", table: "Subscriptions"), kind: .info)
        } else if restoring {
            WaylineNotice(String(localized: "仅恢复来源内容，保留当前设置、个人配置、收藏和覆写。当前版本将可恢复，旧节点不保证可连接。", table: "Subscriptions"), kind: .info)
        } else if source.isLocal {
            WaylineNotice(String(localized: "保留订阅名称、设置和更新记录。文件内容变化后，可在更新记录中恢复上一版本。", table: "Subscriptions"), kind: .info)
        } else {
            WaylineNotice(String(localized: "无法跨地址一键恢复。新地址生效后，将无法恢复到旧地址的版本。", table: "Subscriptions"))
        }
    }
}

extension SubscriptionImpact {
    var prediction: String {
        switch reason {
        case .missing: String(localized: "固定引用将失效", table: "Subscriptions")
        case .restored: String(localized: "引用将恢复可用", table: "Subscriptions")
        case .favorite: String(localized: "将失去收藏节点", table: "Subscriptions")
        default: message
        }
    }
}
