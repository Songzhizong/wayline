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
