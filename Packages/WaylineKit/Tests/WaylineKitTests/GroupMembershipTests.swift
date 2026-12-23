import Testing
import WaylineDomain
import WaylineApplication

private func membershipDocument() throws -> SourceDocument {
    try compilationDocument("""
    proxies:
      - {name: JP, type: http, server: example.invalid, port: 80}
      - {name: US, type: http, server: example.invalid, port: 80}
    proxy-groups:
      - {name: Main, type: select, proxies: [JP, US, DIRECT]}
    rules: ['MATCH,Main']
    """)
}

@Test func membershipModesAndDuplicateNames() throws {
    let doc = try membershipDocument()
    let own = ConfigurationCatalog(doc, label: "A")
    let other = ConfigurationCatalog(try membershipDocument(), label: "B")
    var options = MemberSettings(type: "select")
    func members() -> GroupMembership {
        GroupMembership(document: doc, group: doc[.groups][0], options: options, catalogs: [own, other], personal: nil)
    }
    let original = members()
    #expect(original.count == 3)
    #expect(original.sections.map(\.id) == [.configuration(other.id), .builtins])
    original.add(other.nodes[0].id, to: &options)
    original.add(other.nodes[0].id, to: &options)
    #expect(members().count == 4)
    original.setExcluded(true, names: ["JP", "DIRECT", "missing"], in: &options)
    #expect(options.removed == ["JP", "DIRECT"])
    #expect(members().count == 2)
    members().add(ProxyMember.direct.id, to: &options)
    #expect(options.removed == ["JP"])
    #expect(options.additions == [other.nodes[0].id])
    options.keepOriginal = false
    #expect(members().sections.first?.id == .configuration(own.id))
    #expect(members().originals.isEmpty && members().excluded.isEmpty)
    members().add(own.nodes[1].id, to: &options)
    #expect(members().count == 2)
    options.keepOriginal = true
    #expect(members().count == 3)
    #expect(members().byID[own.nodes[1].id]?.name == "US")
    members().setExcluded(true, names: ["US"], in: &options)
    #expect(options.additions == [other.nodes[0].id])
    members().setExcluded(false, names: ["US", "JP"], in: &options)
    #expect(members().count == 4)
}

@Test func membershipAutomaticGroupAndDynamicScope() throws {
    let doc = try membershipDocument()
    let group = SourceRow(id: 0, title: "Auto", type: "url-test", detail: "", values: ["include-all":"true"], yaml: "")
    var options = MemberSettings(type: group.type)
    func members() -> GroupMembership {
        GroupMembership(document: doc, group: group, options: options, catalogs: [], personal: nil)
    }
    #expect(members().sections.isEmpty)
    #expect(members().dynamic && members().count == 0)
    options.followDefaults = true
    #expect(!members().dynamic)
    options.followDefaults = false
    options.keepOriginal = false
    #expect(!members().dynamic)
}

@Test func manualMembersLeadOnlyInDefaultDisplayOrder() throws {
    let other = ConfigurationCatalog(try membershipDocument(), label: "B")
    var doc = try membershipDocument()
    var options = MemberSettings(type: "select")
    options.additions = other.nodes.reversed().map(\.id)
    doc.links.groups["Main"] = options
    let own = ConfigurationCatalog(doc, label: "A")
    let group = try #require(own.preview(in: [own, other], personal: nil).groups.first)
    let original = own.nodes.map(\.id) + [ProxyMember.direct.id]
    var filter = MemberFilter()
    let delays = [original[0]: 15, options.additions[0]: 300]
    #expect(group.addedIDs == Set(options.additions))
    #expect(filter.apply(to: group, delays: delays).map(\.id) == options.additions + original)
    filter.query = "JP"
    #expect(filter.apply(to: group, delays: delays).map(\.id) == [other.nodes[0].id, original[0]])
    filter.query = ""
    filter.order = .latency
    #expect(filter.apply(to: group, delays: delays).first?.id == original[0])
    filter.order = .name
    #expect(filter.apply(to: group, delays: delays) == filter.apply(to: group.members, delays: delays))
    #expect(group.members.map(\.id) == original + options.additions)
    #expect(group.currentID == original.first)
}
