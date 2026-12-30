import Foundation
import Testing
import WaylineDomain
import WaylineApplication
import WaylineMock
@testable import WaylinePersistence

private func snapshot(_ state: SessionState) -> ProxySelection {
    ProxySelection(profile: state.mockProfile, groups: MockEngine.dashboard.groups[state.mockProfile] ?? [],
                   state: state)
}

@Test func proxyChoicesAreScopedAndValidated() throws {
    var state = SessionState()
    let initial = snapshot(state)
    let primary = Policy.primary.rawValue
    initial.choose("group:auto", in: primary, state: &state)
    let selected = snapshot(state)
    let group = try #require(selected.groups.first { $0.id == primary })
    #expect(selected.selected(group)?.id == "group:auto")
    #expect(selected.resolved(primary)?.id == "hk")
    let saved = state
    selected.choose("us", in: "auto", state: &state)
    selected.choose("missing", in: primary, state: &state)
    selected.choose("office", in: primary, state: &state)
    #expect(state == saved)
    state.mockProfile = "工作方案"
    selected.choose("jp1", in: primary, state: &state)
    #expect(state.mockSelections[state.mockProfile] == nil)
    snapshot(state).choose("builtin:DIRECT", in: primary, state: &state)
    #expect(snapshot(state).resolved(primary) == .direct)
    state.mockProfile = saved.mockProfile
    #expect(snapshot(state).selected(group)?.id == "group:auto")
}

@Test func recentMembersRoundTripAndLegacyFavorites() throws {
    let old = Data(#"{"schemaVersion":1,"mockProfile":"日常方案","mockMode":"规则","mockSelections":{},"mockGroupFavorites":{"日常方案":["game"]}}"#.utf8)
    var state = try JSONDecoder().decode(SessionState.self, from: old)
    let primary = Policy.primary.rawValue
    #expect(state.proxyListLayout == nil)
    #expect(snapshot(state).recentChoices(in: primary).isEmpty)
    let selection = snapshot(state)
    let group = try #require(selection.groups.first { $0.id == primary })
    for member in group.members { selection.choose(member.id, in: primary, state: &state) }
    selection.choose("jp2", in: primary, state: &state)
    state.proxyListLayout = true
    let decoded = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(state))
    #expect(decoded == state)
    #expect(decoded.mockGroupFavorites == ["日常方案": ["game"]])
    let recent = snapshot(decoded).recentChoices(in: primary)
    #expect(recent.map(\.id) == ["jp2", "builtin:DIRECT", "fr", "de", "uk", "us2", "us", "sg", "jp1", "hk2"])
    #expect(SettingsArchive(settings: AppSettings(), state: state).state?.recentChoices == nil)
}

@Test func proxyMemberFilteringPreservesScopeAndOrder() throws {
    let group = try #require(snapshot(SessionState()).groups.first)
    var filter = MemberFilter()
    filter.query = "东京   示例订阅 a"
    #expect(filter.apply(to: group.members, delays: [:]).map(\.id) == ["jp1", "jp2"])
    filter.transport = "VLESS"
    #expect(filter.apply(to: group.members, delays: [:]).map(\.id) == ["jp2"])
    filter.source = "示例订阅 B"
    #expect(filter.apply(to: group.members, delays: [:]).isEmpty)
    filter = MemberFilter()
    filter.order = .latency
    let sorted = filter.apply(to: group.members, delays: ["jp1": 48, "hk": 24])
    #expect(sorted.prefix(2).map(\.id) == ["hk", "jp1"])
    #expect(sorted.dropFirst(2).first?.id == "group:auto")
    #expect(group.members.first?.id == "group:auto")
    #expect(Set(group.members.map(\.id)).count == 12)
}

@Test func proxyChainedSelectionStopsOnCycle() {
    let a = ProxyGroup(id: "a", name: "A", members: [.group(id: "b", name: "B")], currentID: "group:b")
    let b = ProxyGroup(id: "b", name: "B", members: [.group(id: "a", name: "A")], currentID: "group:a")
    let model = ProxySelection(profile: "示例", groups: [a,b], state: SessionState())
    #expect(model.resolved("a") == nil)
    let balance = ProxyGroup(id: "multi", name: "均衡", mode: .balance, members: [.direct], currentID: "builtin:DIRECT")
    #expect(balance.selection(preferred: "builtin:DIRECT") == nil)
}

@Test func sameNameDifferentOrigins() {
    let members = ["A", "B"].map {
        ProxyMember.node(.init(id: $0, name: "香港", region: "香港", source: $0, transport: "VLESS"))
    }
    let group = ProxyGroup(id: "main", name: "主出口", members: members, currentID: "B")
    #expect(group.duplicateNames == ["香港"])
    #expect(group.selection(preferred: "A")?.node?.source == "A")
    #expect(group.selection(preferred: nil)?.node?.source == "B")
}

@Test func recentMembersAreScopedAndClearedWithoutChangingSelections() throws {
    var state = SessionState()
    let primary = Policy.primary.rawValue
    let initial = snapshot(state)
    initial.choose("jp2", in: primary, state: &state)
    initial.choose("us", in: "media", state: &state)
    let before = state
    initial.choose("jp1", in: "auto", state: &state)
    initial.choose("missing", in: primary, state: &state)
    #expect(state == before)
    state.mockProfile = "工作方案"
    #expect(snapshot(state).recentChoices(in: primary).isEmpty)
    snapshot(state).choose("hk", in: primary, state: &state)
    initial.clearHistory(in: primary, state: &state)
    #expect(snapshot(state).recentChoices(in: primary).map(\.id) == ["hk"])
    state.mockProfile = initial.profile
    #expect(snapshot(state).recentChoices(in: primary).map(\.id) == ["jp2"])
    initial.clearHistory(in: primary, state: &state)
    let cleared = snapshot(state)
    #expect(cleared.recentChoices(in: primary).isEmpty)
    #expect(cleared.recentChoices(in: "media").map(\.id) == ["us"])
    #expect(cleared.resolved(primary)?.id == "jp2")
}

@Test func sharedFilterNeverChangesSelection() throws {
    let data = snapshot(SessionState())
    let group = try #require(data.groups.first)
    var filter = MemberFilter()
    filter.source = "示例订阅 A"
    filter.transport = "VLESS"
    filter.order = .latency
    filter.query = "   日本  示例订阅 a "
    let members = filter.apply(to: group.members, delays: MockEngine.sampleDelays)
    #expect(members.map(\.id) == ["jp2"])
    #expect(data.selected(group)?.id == "hk2")
    filter.query = ""
    #expect(filter.apply(to: group.members, delays: MockEngine.sampleDelays).map(\.id) == ["hk2", "jp2"])
    #expect(data.selected(group)?.id == "hk2")
}

@Test func independentGlobalExitAndRestoration() throws {
    let a = UUID(), b = UUID()
    func source(_ owner: UUID, _ label: String) throws -> ConfigurationCatalog {
        let doc = try SourceYAML.document("""
        proxies: [{name: US, type: http, server: example.invalid, port: 80}]
        rules: ['MATCH,US']
        """, id: owner, version: UUID())
        return ConfigurationCatalog(try SourceOverrides().merge(doc), label: label)
    }
    let first = try source(a, "North"), second = try source(b, "South")
    let sources = [first, second]
    let local = try #require(first.nodes.first), foreign = try #require(second.nodes.first)
    var state = SessionState()
    state.mockProfile = first.key
    let groups = first.preview(in: sources, personal: nil).groups
    let snapshot = ProxySelection(profile: first.key, groups: groups, state: state)
    let follow = GlobalRoute(selection: snapshot, sources: sources, library: nil, primary: first.defaultOutlet, pin: nil)
    #expect(first.defaultOutlet == local.id)
    #expect(follow.result == .available(.node(local)))
    let pinned = GlobalRoute(selection: snapshot, sources: sources, library: nil, primary: first.defaultOutlet, pin: foreign.id)
    #expect(pinned.apply(to: &state))
    #expect(pinned.label == "South / US")
    #expect(RulePlan([], paused: false, mode: .global, global: pinned).globalTarget == foreign.id)
    #expect(RulePlan([], paused: false, mode: .direct, global: pinned).globalTarget == nil)
    #expect(ConfigurationCatalog(index: first.index, id: first.id, version: first.version, label: first.label, revision: 0).defaultOutlet == first.defaultOutlet)
    #expect(pinned.protects(foreign.id))
    #expect(state.mockSelections.isEmpty)
    let data = try JSONEncoder().encode(state)
    #expect(!String(decoding: data, as: UTF8.self).contains("South"))
    state = try JSONDecoder().decode(SessionState.self, from: data)
    #expect(state.globalExits?[first.key] == foreign.id)
    #expect(state.globalExits?[second.key] == nil)
    let invalid = GlobalRoute(selection: snapshot, sources: [first], library: nil, primary: first.defaultOutlet, pin: foreign.id)
    let before = state
    #expect(!invalid.apply(to: &state))
    #expect(RulePlan([], paused: false, mode: .global, global: invalid).globalTarget == nil)
    #expect(state == before)
    #expect(follow.apply(to: &state))
    #expect(state.globalExits?[first.key] == nil)
}

@Test func globalGroupResolutionDoesNotInventExits() {
    let node = ProxyMember.node(ProxyNode(id: "test", name: "Demo", region: "", source: "", transport: "http"))
    let auto = ProxyGroup(id: "auto", name: "Auto", mode: .balance, members: [node], currentID: nil)
    let group = ProxyGroup(id: "main", name: "Main", members: [.group(id: "auto", name: "Auto"), .direct], currentID: "group:auto")
    let pending = ProxyGroup(id: "waiting", name: "Pending", members: [], currentID: nil, pendingProviders: true)
    let cycle = ProxyGroup(id: "loop", name: "Loop", members: [.group(id: "loop", name: "Loop")], currentID: "group:loop")
    var state = SessionState()
    func route() -> GlobalRoute {
        GlobalRoute(selection: ProxySelection(profile: "", groups: [group, auto, pending, cycle], state: state),
                    sources: [], library: nil, primary: nil, pin: nil)
    }
    #expect(route().result == .unselected)
    #expect(route().resolve("group:main") == .available(.group(id: "auto", name: "Auto")))
    #expect(route().resolve("group:waiting") == .pending)
    #expect(route().resolve("group:loop") == .missing)
    state.mockSelections[""] = ["main": ProxyMember.direct.id]
    #expect(route().resolve("group:main") == .missing)
    state.mockSelections[""] = ["main": "gone"]
    #expect(route().resolve("group:main") == .missing)
}

@Test func indexedGroupPreservesMemberOrderAndFilterScope() throws {
    let a = ProxyMember.node(.init(id: "a", name: "重复", region: "", source: "Beta", transport: "SS"))
    let b = ProxyMember.node(.init(id: "b", name: "重复", region: "", source: "Alpha", transport: "HTTP"))
    let group = ProxyGroup(id: "demo", name: "示例", members: [.direct, a, b, .reject],
                           currentID: "a", addedIDs: ["b"])
    #expect(group.members == [.direct, a, b, .reject])
    #expect(group.displayMembers == [b, .direct, a, .reject])
    #expect(group.nodeCount == 2 && group.sources == ["Alpha", "Beta"] && group.transports == ["HTTP", "SS"])
    #expect(group.member(id: "b") == b && group.member(id: "gone") == nil)
    var filter = MemberFilter()
    filter.query = "重复"
    #expect(filter.apply(to: group, delays: [:]) == [b, a])
    filter.order = .latency
    #expect(filter.apply(to: group, delays: [:]) == [a, b])
    #expect(throws: CancellationError.self) {
        try filter.apply(to: group.members, delays: [:]) { throw CancellationError() }
    }
}

@Test @MainActor func retiredChoicePreservesNewerSelectionAndHistory() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = SettingsFiles(directory: root)
    let profile = UUID().uuidString, group = profile + ":auto"
    let digest = "wl_pick_" + String(repeating: "a", count: 64)
    let id = digest + ".wl_pd_" + String(repeating: "b", count: 32)
    let node = ProxyNode(id: id, name: "B", region: "", source: "Pool", transport: "http")
    let item = ProxyGroup(id: group, name: "Pick", members: [.direct, .node(node)], currentID: ProxyMember.direct.id)
    var state = SessionState()
    state.mockProfile = profile
    state.mockSelections = [profile: [group: digest], "other": [group: id], "personal": ["personal:x": id]]
    let current = ProxySelection(profile: profile, groups: [item], state: state)
    #expect(current.selected(item)?.id == id)
    current.choose(id, in: group, state: &state)
    try files.saveState(state)
    let settings = SettingsStore(repository: files)
    #expect(settings.updateState { current.clearRemoved([group: id, "personal:x": id], state: &$0) })
    let reset = try files.loadState()
    #expect(reset.mockSelections[profile]?[group] == nil)
    #expect(reset.mockSelections["personal"] == state.mockSelections["personal"])
    #expect(reset.mockSelections["other"] == state.mockSelections["other"])
    #expect(reset.recentChoices == state.recentChoices)
    #expect(settings.saveChoice { current.choose(ProxyMember.direct.id, in: group, state: &$0) })
    #expect(settings.updateState { current.clearRemoved([group: id], state: &$0) })
    #expect(try files.loadState().mockSelections[profile]?[group] == ProxyMember.direct.id)
}
