import Foundation
import Testing
@testable import WaylineBridgeMihomo
import WaylineDomain

struct DNSVersionTests {
    @Test func installedPolicyCommandsKeepLeaseWithoutResendingRoutes() throws {
        for op in ["stats", "clear", "erase", "check"] {
            var request = DNSRequest(op, config: DNSSettings(), network: DNSNetwork(),
                                     routes: DNSRoutes(names: ["main": "group"], version: "two"))
            request.canary = "check.example.org"
            let data = try JSONEncoder().encode(request)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String:String])
            #expect(object == ["op": op, "version": "two", "canary": "check.example.org"])
        }
    }

    @Test func sameNamesDoNotReuseAnOlderRuntime() throws {
        let names = ["main": "group", "node": "example"]
        let first = DNSRoutes(names: names, version: "one")
        let next = DNSRoutes(names: names, version: "two")
        #expect(first != next)
        let live = DNSMeasurement(liveRoutes: first)
        let temporary = DNSMeasurement(routes: names, directory: "example", version: "two", protectedCore: nil, close: {})
        #expect(live.routes == first)
        #expect(temporary.routes == next)
        for op in ["start", "update", "probe", "measure"] {
            let request = DNSRequest(op, config: DNSSettings(), network: DNSNetwork(), routes: first)
            let data = try JSONEncoder().encode(request)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String:Any])
            #expect(object["routes"] as? [String:String] == names)
            #expect(object["version"] as? String == "one")
        }
    }
}
