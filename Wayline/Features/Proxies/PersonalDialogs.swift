import SwiftUI
import WaylineDomain
import WaylineApplication
import WaylinePersistence

enum PersonalPage: String, Identifiable, CaseIterable {
    case servers = "代理服务器", chains = "代理链"
    var id: Self { self }
    @MainActor private static let serverImage = image(named: "PersonalServer")
    @MainActor private static let chainImage = image(named: "PersonalChain")

    private static func image(named name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "svg").flatMap(NSImage.init(contentsOf:))
    }

    @MainActor @ViewBuilder func icon(size: CGFloat) -> some View {
        let artwork = self == .servers ? Self.serverImage : Self.chainImage
        let fallback = self == .servers ? "server.rack" : "link"
        (artwork.map { Image(nsImage: $0) } ?? Image(systemName: fallback))
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    func count(in library: PersonalLibrary) -> Int {
        switch self {
        case .servers: library.servers.count + library.links.count
        case .chains: library.chains.count
        }
    }

    var add: String {
        switch self {
        case .servers: String(localized: "添加服务器")
        case .chains: String(localized: "新建代理链", table: "Proxies")
        }
    }

    var create: PersonalAction {
        switch self {
        case .servers: .edit(.nodes, nil)
        case .chains: .chain(nil)
        }
    }
}

enum PersonalAction {
    case edit(ResourceKind, Int?, copy: Bool = false)
    case chain(PersonalLibrary.Chain?)
    case link(PersonalLibrary.Link?)
    case remove(UUID, String)
}

struct PersonalSheet: Identifiable {
    let id = UUID()
    let action: PersonalAction
    let revision: UUID
}

struct PersonalDialog: View {
    @Environment(\.wayline) private var theme
    @Environment(\.dismiss) private var dismiss
    let overview: OverviewModel
    private var model: PersonalModel { overview.personal }
    let sheet: PersonalSheet
    let completed: (PersonalAction) -> Void
    @ViewState private var name = ""
    @ViewState private var error: String?
    @ViewState private var source: UUID?
    @ViewState private var choices: [String] = []
    @ViewState private var selected = ""
    @ViewState private var search = ""
    @ViewState private var preferences = ServerPreferences()
    @ViewState private var members: [UUID] = []
    @ViewState private var followGlobalTest = true
    @ViewState private var references = [String: PersonalLibrary.GroupNode]()
    @ViewState private var loading = false

    var body: some View {
        Group {
            switch sheet.action {
            case .edit(let kind, let index, let copy):
                if let doc = model.document, let store = model.sources {
                    let row = index.flatMap { doc[kind].indices.contains($0) ? doc[kind][$0] : nil }
                    let request = SourceEditorRequest(document: doc, action: .record(kind, row, copy: copy))
                    let group = kind == .groups ? index.flatMap { model.value.groups.indices.contains($0) ? model.value.groups[$0] : nil } : nil
                    let follows = group == nil || group?.followGlobalTest == true
                    let original = group?.memberSources ?? []
                    let initial = kind == .nodes ? index.flatMap { model.value.servers.indices.contains($0) ? model.value.servers[$0].preferences : nil } ?? .init() : ServerPreferences()
                    SourceEditor(request: request, item: nil, store: store,
                                 memberSources: kind == .groups ? $members : nil, initialSources: original,
                                 followGlobalTest: $followGlobalTest, initialFollowGlobal: follows,
                                 groupNodes: kind == .groups ? $references : nil,
                                 serverPreferences: kind == .nodes ? $preferences : nil, initialPreferences: initial) { change in
                        var selected = [PersonalLibrary.GroupNode]()
                        if case .fragment(.groups, _, let yaml) = change, !references.isEmpty {
                            let fields = try PersonalEditor.draft(.groups, yaml: yaml, fields: [:]).values
                            selected = GroupSettings.list(fields["proxies"]).compactMap { references[$0] }
                        }
                        try await model.save(.resource(change, sources: members, preferences: kind == .nodes ? preferences : nil,
                                                       nodes: selected, followGlobalTest: followGlobalTest), revision: sheet.revision)
                        completed(sheet.action)
                    }.onAppear {
                        followGlobalTest = follows
                        members = original
                        preferences = initial
                        references = Dictionary(uniqueKeysWithValues: (group?.memberNodes ?? []).map { ($0.key, $0) })
                    }
                }
            case .chain(let chain):
                ChainEditor(model: model, chain: chain, error: error, cancel: { dismiss() }) { save(.chain($0)) }
            case .link(let existing):
                linkEditor(existing).onAppear {
                    preferences = existing?.preferences ?? .init()
                    source = existing?.source
                }
            case .remove(let id, let label):
                FrostDialog(size: .small, title: String(localized: "删除「\(label)」？", table: "Proxies"), subtitle: String(localized: "我的代理"), symbol: "trash",
                            error: error, busy: model.busy, destructive: true, cancel: { dismiss() },
                            primary: String(localized: "删除"), submit: { save(.remove(id)) }) {
                    Text("删除后无法撤销。移除节点引用不会修改来源配置。", tableName: "Proxies")
                }
            }
        }
        .environment(overview)
        .interactiveDismissDisabled()
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validName: Bool { GroupSettings.validName(cleanName) && !SourcePrivacy.sensitive(cleanName) }

    private func linkEditor(_ existing: PersonalLibrary.Link?) -> some View {
        FrostDialog(size: .standard, title: existing == nil ? String(localized: "引用配置节点", table: "Proxies") : String(localized: "编辑引用", table: "Proxies"), subtitle: String(localized: "按配置和原始名称关联，不复制凭据。", table: "Proxies"), symbol: "link",
                    error: error, busy: model.busy, enabled: !loading && validName && choices.contains(selected),
                    shortcut: .submitAndSave, cancel: { dismiss() }, primary: existing == nil ? String(localized: "引用") : String(localized: "保存"), submit: {
            guard let source else { return }
            if let existing {
                var link = PersonalLibrary.Link(id: existing.id, source: source, original: selected, name: existing.name)
                link.preferences = preferences
                save(.rebind(link))
            } else {
                var link = PersonalLibrary.Link(source: source, original: selected, name: cleanName)
                link.preferences = preferences
                save(.link(link))
            }
        }) {
            if let existing {
                Text("保留「\(existing.name)」的名称。使用此引用的代理链和策略组也会改用新节点。", tableName: "Proxies")
                WaylineInfoRow(String(localized: "原节点", table: "Proxies"), value: existing.original)
            }
            if model.sources?.items.isEmpty != false {
                WaylineNotice(String(localized: "请先在「订阅」中添加在线订阅或导入本地文件。", table: "Proxies"), kind: .info)
            }
            WaylinePicker(title: String(localized: "profiles.picker.label", defaultValue: "Profile", table: "Proxies"), selection: $source, choices: [(nil, String(localized: "选择配置"))] + (model.sources?.items ?? []).map {
                (Optional($0.id), model.sources?.displayLabel(for: $0) ?? $0.name)
            }, showsTitle: true)
            WaylineSearchField(title: String(localized: "搜索名称"), query: $search, label: String(localized: "查找节点", table: "Proxies"))
            if loading { WaylineLoadingState(String(localized: "正在读取节点…", table: "Proxies"), style: .local, delayed: true) }
            else {
                List(choices.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { item in
                    Button { selected = item; name = existing?.name ?? item } label: {
                        HStack { MemberLabel.sourceNode(item); Spacer(); if item == selected { Image(systemName: "checkmark") } }
                            .contentShape(Rectangle())
                    }.buttonStyle(.waylineRow).accessibilityAddTraits(selected == item ? .isSelected : [])
                        .waylineScrollContent(parentInset: theme.metrics.section)
                }.waylineNativeList(parentInset: theme.metrics.section).frame(height: 180)
            }
            if existing == nil { DialogField(title: String(localized: "个人代理名称", table: "Proxies"), text: $name) }
            ServerPreferencesForm(preferences: $preferences)
            Text("仅列出无前置代理且名称可显示的独立节点。", tableName: "Proxies").foregroundStyle(.secondary)
        }.task(id: source) {
            choices = []; selected = ""; name = ""; error = nil; loading = false
            guard let store = model.sources, let item = store.items.first(where: { $0.id == source }) else { return }
            loading = true
            defer { if source == item.id { loading = false } }
            do {
                let doc = try await store.document(for: item, cacheForEditing: false)
                guard !Task.isCancelled else { return }
                guard !doc.mergeBlocked else { throw SourceIssue.invalid(String(localized: "请先修复来源配置。", table: "Proxies")) }
                choices = doc.personalEndpoints.map(\.title)
                if let existing, existing.source == source, choices.contains(existing.original) {
                    selected = existing.original
                    name = existing.name
                }
                if choices.isEmpty { error = String(localized: "这份配置中没有可直接引用的独立节点。", table: "Proxies") }
            } catch { if !Task.isCancelled { self.error = sourceMessage(error) } }
        }
    }

    private func save(_ change: PersonalLibrary.Change) {
        Task {
            do {
                if case .chain(let chain) = change, chain.relay.groupID != nil {
                    // A group can already contain the chain being edited. Check the proposed
                    // dependency graph before persisting, including cross-source overrides.
                    let route = overview.global, catalog = model.catalog, active = overview.current
                    let library = model.value
                    do {
                        try await Task.detached {
                            var draft = library
                            draft.chains.removeAll { $0.id == chain.id }
                            draft.chains.append(chain)
                            _ = try ConfigurationComposer.compose(route: route,
                                preview: active?.preview(in: route.sources, personal: catalog), rules: nil,
                                library: draft, personal: catalog, paused: true, mode: .direct,
                                measurementNodes: [PersonalLibrary.key(chain.id)])
                        }.value
                    } catch let issue as ConfigurationComposer.Issue { throw SourceIssue.invalid(issue.message) }
                }
                try await model.save(change, revision: sheet.revision)
                completed(sheet.action)
                dismiss()
            } catch { self.error = sourceMessage(error) }
        }
    }
}
