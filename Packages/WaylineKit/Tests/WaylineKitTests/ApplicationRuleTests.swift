import Foundation
import Testing
@testable import WaylineBridgeMihomo
import WaylineDomain
import WaylineApplication

@Test func applicationDirectoryBoundary() throws {
    let root = #"/Applications/编辑器 + (A,B); [X]*?^$|\1.app"#
    var rule = PersonalRule()
    rule.name = "Editor"
    rule.exit = .direct
    rule.bundlePaths = [root]
    let parsed = ParsedRule(try rule.expression(target: "DIRECT"))
    #expect(parsed.type == "PROCESS-PATH-REGEX")
    let pattern = try NSRegularExpression(pattern: parsed.payload, options: .caseInsensitive)
    func matches(_ path: String) -> Bool {
        pattern.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
    #expect(matches(root + "/Contents/MacOS/Main"))
    #expect(matches(root + "/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"))
    for path in [root, root + "/", root + "2/Helper", root + ".bak/Main", "/tmp" + root + "/Main",
                 root.lowercased() + "/Main", "/usr/bin/git", "/opt/bin/python", "/usr/local/bin/node",
                 root.replacingOccurrences(of: "*", with: "Other") + "/Main"] {
        #expect(!matches(path))
    }
    rule.processes = ["Worker", "/opt/a,b/(tool)"]
    rule.addresses = ["dev.example"]
    rule.ports = "443/8000-8002"
    rule.transport = .udp
    let text = try #require(RulePlan([rule], paused: false, mode: .direct).prefix { _ in "DIRECT" }.first?.text)
    #expect(text.hasPrefix("AND,((OR,((PROCESS-PATH-REGEX,"))
    #expect(text.contains(#"(PROCESS-NAME,Worker),(PROCESS-PATH-REGEX,^/opt/a\x2Cb/\x28tool\x29\z)"#))
    #expect(text.hasSuffix("(DOMAIN,dev.example),(DST-PORT,443/8000-8002),(NETWORK,UDP)),DIRECT"))
    for path in ["", "Editor.app", "/Applications", "/a/../Editor.app", "/a//Editor.app", "/a\n.app"] {
        rule.bundlePaths = [path]
        #expect(rule.issue != nil)
    }
}

@Test func legacyExecutableStaysExact() throws {
    let path = "/Applications/Editor.app/Contents/MacOS/Editor"
    var old = PersonalRule()
    old.processes = [path]
    old.bundleIdentifiers = [path: "test.editor"]
    let bytes = try JSONEncoder().encode(old)
    #expect(!String(decoding: bytes, as: UTF8.self).contains("bundlePaths"))
    let restored = try JSONDecoder().decode(PersonalRule.self, from: bytes)
    #expect(restored.applications == [.executable(path)])
    #expect(try restored.copy().expression(target: "DIRECT") == "PROCESS-PATH," + path + ",DIRECT")
}

@Test func applicationCoverage() {
    var parent = PersonalRule()
    parent.bundlePaths = ["/Apps/Test.app"]
    var child = parent.copy()
    child.bundlePaths = ["/Apps/Test.app/Helpers/Service.app"]
    #expect(RuleCoverage.warnings([parent, child])[child.id]?.complete == true)
    #expect(RuleCoverage.warnings([child, parent])[parent.id]?.complete == false)
    child.processes = ["Service"]
    #expect(RuleCoverage.warnings([parent, child])[child.id]?.complete == false)
    child.bundlePaths = ["/Apps/Test.app2.app"]
    #expect(RuleCoverage.warnings([parent, child]).isEmpty)
    child.processes = ["/Apps/Test.app/Contents/MacOS/Service"]
    #expect(RuleCoverage.warnings([parent, child])[child.id]?.complete == false)
    parent.enabled = false
    #expect(RuleCoverage.warnings([parent, child]).isEmpty)
}

// Fixture paths captured from macOS. No installed applications or process lookup required.
// The wire format below was checked offline with mihomo v1.19.35 ParseRule and Match.
@Test func codeAndChromeApplicationPredicates() throws {
    let code = "/Applications/Visual Studio Code.app"
    let chrome = "/Applications/Google Chrome.app"
    let plugin = code + "/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"
    let renderer = chrome + "/Contents/Frameworks/Google Chrome Framework.framework/Versions/159.0.8154.110"
        + "/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
    let codePattern = #"(?-i)^/Applications/Visual Studio Code\x2Eapp/[^/]"#
    let chromePattern = #"(?-i)^/Applications/Google Chrome\x2Eapp/[^/]"#
    let apps = "OR,((PROCESS-PATH-REGEX,\(codePattern)),(PROCESS-PATH-REGEX,\(chromePattern)))"
    var rule = PersonalRule()
    rule.name = "Development"
    rule.exit = .direct
    rule.bundlePaths = [code, chrome]
    #expect(try rule.expression(target: "DIRECT") == apps + ",DIRECT")

    rule.addresses = ["dev.example", "test.example"]
    rule.ports = "443/8000-8002"
    rule.transport = .tcp
    let conditions = "(OR,((DOMAIN,dev.example),(DOMAIN,test.example))),(DST-PORT,443/8000-8002),(NETWORK,TCP)"
    let plan = RulePlan([rule], paused: false, mode: .direct)
    #expect(try plan.prefix { _ in nil }.first?.text == "AND,((\(apps)),\(conditions)),DIRECT")

    func matches(_ pattern: String, _ path: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
    for (pattern, main, helper, other) in [
        (codePattern, code + "/Contents/MacOS/Code", plugin, renderer),
        (chromePattern, chrome + "/Contents/MacOS/Google Chrome", renderer, plugin)
    ] {
        #expect(try matches(pattern, main))
        #expect(try matches(pattern, helper))
        #expect(try !matches(pattern, other))
        #expect(try !matches(pattern, helper.replacingOccurrences(of: ".app/", with: ".app.bak/")))
    }

    // A selected Helper must remain exact even when its literal parentheses appear inside AND(OR(...)).
    rule.bundlePaths = nil
    rule.processes = [plugin, renderer]
    let predicates = try rule.applications.map { item in
        var single = PersonalRule()
        single.processes = [item.value]
        let parsed = ParsedRule(try single.expression(target: "DIRECT"))
        #expect(parsed.type == "PROCESS-PATH-REGEX")
        #expect(!parsed.payload.contains(where: { "(),".contains($0) }))
        #expect(try matches(parsed.payload, item.value))
        #expect(try !matches(parsed.payload, item.value + " Backup"))
        #expect(try !matches(parsed.payload, item.value.replacingOccurrences(of: "(", with: "")))
        return "(PROCESS-PATH-REGEX,\(parsed.payload))"
    }
    let exact = "OR,(" + predicates.joined(separator: ",") + ")"
    #expect(try rule.expression(target: "DIRECT") == "AND,((\(exact)),\(conditions)),DIRECT")
}

@Test func applicationBatchInputAndLiteralOverride() throws {
    typealias Input = PersonalRule.ApplicationInput
    let text = """
    "Visual Studio Code.app"; “Code Helper (Plugin)”；claude
    dev.kiro.desktop;id:test.app;opencode-cli;antigravity.exe;
    language_server_macos_*; /opt/node/*/bin/node; "semi;colon";=Tool*;=dev.a.b;=/Apps/A?.app
    """
    let items = try Input.parse(text)
    #expect(items == [
        .bundleName("Visual Studio Code.app"), .condition(.name("Code Helper (Plugin)")), .condition(.name("claude")),
        .identifier("dev.kiro.desktop"), .identifier("test.app"), .condition(.name("opencode-cli")),
        .condition(.name("antigravity.exe")), .condition(.namePattern("language_server_macos_*")),
        .condition(.pathPattern("/opt/node/*/bin/node")), .condition(.name("semi;colon")),
        .condition(.name("Tool*")), .condition(.name("dev.a.b")), .condition(.executable("/Apps/A?.app"))
    ])
    for bad in [";", "\"\"", "\"unclosed", "abc\"", "\"two\"items", "id:", "relative/path", "*", "??", "/*",
                "/opt/**/node", "/a/../*/node", "/a/*/", "/a//*/tool", "=", "a\n\"b"] {
        #expect(throws: SourceIssue.self) { try Input.parse(bad) }
    }
}

@Test func savedApplicationScopesNeverPromoteLiterals() throws {
    var legacy = PersonalRule()
    legacy.processes = ["worker*", "/opt/v?/tool", "Name.app", "dev.test.app", "\"Old\""]
    let oldData = try JSONEncoder().encode(legacy)
    #expect(!String(decoding: oldData, as: UTF8.self).contains("processPatterns"))
    var rule = try JSONDecoder().decode(PersonalRule.self, from: oldData)
    let old = try rule.expression(target: "DIRECT")
    #expect(old.contains("(PROCESS-NAME,worker*),(PROCESS-PATH,/opt/v?/tool)"))
    #expect(rule.applications == legacy.applications)
    try rule.addApplication(.bundle("/Apps/Name.app"), identifier: "dev.test.app")
    try rule.addApplication(.name("WORKER*"))
    try rule.addApplication(.namePattern("worker*"))
    try rule.addApplication(.namePattern("WORKER*"))
    try rule.addApplication(.pathPattern("/opt/v?/tool"))
    #expect(rule.applications.count == legacy.processes.count + 3)
    #expect(rule.processes == legacy.processes)
    let copy = rule.copy()
    #expect(copy.id != rule.id && copy.applications == rule.applications)
    #expect(try JSONDecoder().decode(PersonalRule.self, from: JSONEncoder().encode(copy)) == copy)
    rule.removeApplication(at: 0)
    #expect(rule.bundleIdentifiers?.isEmpty == true)
    rule.removeApplication(at: legacy.processes.count)
    #expect(rule.processPatterns == ["/opt/v?/tool"])
    rule.removeApplication(at: legacy.processes.count)
    #expect(try rule.expression(target: "DIRECT") == old)
    #expect(throws: SourceIssue.self) { try rule.addApplication(.executable("relative")) }
    #expect(throws: SourceIssue.self) { try rule.addApplication(.pathPattern("tool*")) }
    #expect(throws: SourceIssue.self) { try rule.addApplication(.namePattern("/path/*")) }
}

@Test func applicationGlobBoundariesAndCombinations() throws {
    var rule = PersonalRule()
    let path = "/Apps/Test (A,B).app/Versions/v*.*.*/Tool?"
    rule.processPatterns = [path]
    let parsed = ParsedRule(try rule.expression(target: "DIRECT"))
    #expect(parsed.type == "PROCESS-PATH-REGEX")
    let regex = try NSRegularExpression(pattern: parsed.payload, options: .caseInsensitive)
    func matches(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    let base = "/Apps/Test (A,B).app/Versions/v1.2.3/"
    #expect(matches(base + "Tool甲"))
    #expect(matches(base + "Tool1"))
    for bad in [base + "Tool12", base + "Tool/", base + "Tool", base + "bin/Tool1", base + "tool1",
                base + "Tool1.bak", "/tmp" + base + "Tool1", "/Apps/Test (A,B).app/Versions/v1/a.2.3/Tool1"] {
        #expect(!matches(bad))
    }
    rule.processPatterns = ["language_server_*", "Helper (?)", path]
    rule.bundlePaths = ["/Apps/Editor.app"]
    rule.processes = ["cli", "/bin/tool"]
    rule.ports = "443"
    rule.transport = .tcp
    rule.addresses = ["dev.example"]
    let raw = try rule.expression(target: "DIRECT")
    #expect(raw.hasPrefix("AND,((OR,((PROCESS-PATH-REGEX,"))
    #expect(raw.contains("(PROCESS-NAME,cli),(PROCESS-PATH,/bin/tool),(PROCESS-NAME-WILDCARD,language_server_*)"))
    #expect(raw.contains(#"(PROCESS-NAME-REGEX,^Helper \x28[^/]\x29\z)"#))
    #expect(raw.hasSuffix("(DOMAIN,dev.example),(DST-PORT,443),(NETWORK,TCP)),DIRECT"))
    #expect(RuleCoverage.warnings([rule, rule.copy()]).count == 1)
    var exact = rule.copy()
    exact.processes = ["language_server_arm"]
    exact.bundlePaths = nil
    exact.processPatterns = nil
    #expect(RuleCoverage.warnings([rule, exact]).isEmpty)
}

@Test func personalConditionsAndCorePreview() throws {
    var rule = PersonalRule()
    rule.name = "App"
    rule.exit = .direct
    rule.bundlePaths = ["/Applications/Test (A).app"]
    rule.addresses = ["2001:db8::1", "*.example.org"]
    rule.ports = "80/443"
    #expect(rule.issue == nil)
    let expression = try rule.expression(target: "DIRECT")
    #expect(MihomoBridge.preview(rule, target: "DIRECT") == expression)
    #expect(expression.contains("IP-CIDR,2001:db8::1/128"))
    for invalid in ["80/", "-1", "65536", "443-80", "80,443"] {
        rule.ports = invalid
        #expect(rule.issue != nil)
        #expect(MihomoBridge.preview(rule, target: "DIRECT") == nil)
    }
    rule.ports = ""
    for invalid in ["192.0.2.1/33", "::1/129", "host/path"] {
        rule.addresses = [invalid]
        #expect(rule.issue != nil)
        #expect(MihomoBridge.preview(rule, target: "DIRECT") == nil)
    }
}
