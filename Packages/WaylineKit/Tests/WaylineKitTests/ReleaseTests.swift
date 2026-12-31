import Foundation
import Testing
import WaylineApplication

@Test func stableReleaseComparison() {
    func check(_ tag: String, preview: Bool = false) -> ReleaseCheck {
        let data = Data(#"{"tag_name":"\#(tag)","draft":false,"prerelease":\#(preview)}"#.utf8)
        return ReleaseCheck.evaluate(local: "0.9.0", status: 200, data: data)
    }
    #expect(check("v0.10.0") == .newer("v0.10.0"))
    #expect(check("0.9") == .current)
    #expect(check("0.8.12") == .current)
    #expect(check("v0.9.1") == .newer("v0.9.1"))
    #expect(check("V1.0.0", preview: true) == .unavailable)
    for tag in ["0.9.0-rc1", "1..2", "release", "v", "1.0.0.4"] {
        #expect(check(tag) == .invalidVersion)
    }
}

@Test func releaseFailuresNeverAppearCurrent() {
    for (status, expected) in [(404, ReleaseCheck.unavailable), (429, .rateLimited), (503, .failed), (200, .failed)] {
        #expect(ReleaseCheck.evaluate(local: "0.1.0", status: status, data: Data()) == expected)
    }
}

@Test func installableReleaseRequiresUniqueMatchingImage() throws {
    func evaluate(_ names: [String]) throws -> ReleaseCheck {
        let data = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v1.0.0", "draft": false, "prerelease": false,
            "assets": names.map { ["name": $0] }
        ])
        return ReleaseCheck.evaluate(local: "0.9.9", status: 200, data: data, chip: "Intel")
    }
    let intel = "Wayline-1.0.0-13-Intel.dmg"
    let short = "Wayline-1.0.0-Intel.dmg"
    #expect(try evaluate([short, short + ".sha256", "Wayline-1.0.0-Apple-Silicon.dmg"]) == .installable(tag: "v1.0.0", image: short))
    #expect(try evaluate([short, intel]) == .newer("v1.0.0"))
    #expect(try evaluate(["Wayline-1.0.0--Intel.dmg", "Wayline-0.9.0-Intel.dmg"]) == .newer("v1.0.0"))
    #expect(try evaluate([intel, "Wayline-1.0.0-13-Apple-Silicon.dmg"]) == .installable(tag: "v1.0.0", image: intel))
    #expect(try evaluate([intel, "Wayline-1.0.0-14-Intel.dmg"]) == .newer("v1.0.0"))
    #expect(try evaluate(["Wayline-1.0.0-../Intel.dmg", "Wayline-0.9.0-13-Intel.dmg"]) == .newer("v1.0.0"))
}
