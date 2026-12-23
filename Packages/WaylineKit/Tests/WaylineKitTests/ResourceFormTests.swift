import Testing
import WaylineDomain

struct ResourceFormTests {
    @Test func blankAndClearedFields() {
        for kind in ResourceKind.allCases {
            let key = kind.isProvider ? "provider" : "name"
            #expect(!kind.formChanged([key: ""], from: [:]))
            #expect(kind.formChanged([key: ""], from: [key: "example"]))
            #expect(kind.formChanged([key: "example"], from: [:]))
        }
    }

    @Test func nodeControls() {
        for type in ["socks5", "trojan"] {
            let original = NodeSettings(type).defaults
            var fields = original
            fields["server"] = ""
            fields["udp"] = "false"
            #expect(!ResourceKind.nodes.formChanged(fields, from: original))
            fields["udp"] = "true"
            #expect(ResourceKind.nodes.formChanged(fields, from: original))
            fields["udp"] = "false"
            fields["password"] = "false"
            #expect(ResourceKind.nodes.formChanged(fields, from: original))
        }
    }

    @Test func membersRestoredInOrder() {
        let initial = ["type": "select", "proxies": "DIRECT\nREJECT"]
        var draft = GroupDraft()
        var values = initial
        draft.acceptYAML(values)
        draft.replace(draft.members.reversed(), fields: &values)
        #expect(ResourceKind.groups.formChanged(draft.serialized(values), from: initial))
        draft.replace(draft.members.reversed(), fields: &values)
        #expect(!ResourceKind.groups.formChanged(draft.serialized(values), from: initial))
    }

    @Test func providers() {
        #expect(!ResourceKind.proxyProviders.formChanged(["health-check.enable": "false", "health-check.lazy": "true"], from: [:]))
        #expect(ResourceKind.proxyProviders.formChanged(["override.udp": "false"], from: [:]))
        #expect(!ResourceKind.ruleProviders.formChanged(["size-limit": "0"], from: [:]))
        #expect(ResourceKind.ruleProviders.formChanged(["interval": "0"], from: ["interval": "86400"]))
    }
}
