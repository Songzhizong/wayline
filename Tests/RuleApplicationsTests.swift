import SwiftUI
import WaylineDomain

// Run with Scripts/test-rule-applications.sh. Only temporary bundles are inspected.
@main @MainActor
private struct RuleApplicationsTests {
    static func main() throws {
        ruleGlyphs()
        applicationIconSizing()
        try ruleChanges()
        try batchInput()
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }
        let id = "test.fixture.editor"
        func fixture(_ folder: String) throws -> URL {
            let url = root.appending(path: folder + "/Editor.app")
            let contents = url.appending(path: "Contents")
            try files.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
            let plist = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Editor"]
            try PropertyListEncoder().encode(plist).write(to: contents.appending(path: "Info.plist"))
            try Data().write(to: contents.appending(path: "MacOS/Editor"))
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: contents.appending(path: "MacOS/Editor").path)
            return url
        }
        let a = try fixture("A"), b = try fixture("B")
        let lookup = RuleApplications(running: { [a] }, byID: { _ in [a,b] }, installed: { [a,b] })
        var rule = PersonalRule()
        var entry = ApplicationEntry(text: "Editor.app;test.fixture.editor;Missing.app;cli;CLI")
        let review = try entry.apply(to: &rule, using: lookup)
        precondition(review && entry.pending.map { $0.choices.count } == [2,2,0])
        precondition(rule.applications == [.name("cli")])
        try RuleApplications.add(a, to: &rule, requireApp: true)
        precondition(rule.bundleIdentifiers?[a.path] == id)
        precondition(!RuleApplications.available(a.path, id: "other.id"))
        try files.removeItem(at: a)
        precondition(!RuleApplications.available(a.path, id: id))
        precondition(RuleApplications.candidates(lookup.byID(id), id: id).map(\.path) == [b.path])
        precondition(rule.bundlePaths == [a.path])
        rule.removeApplication(at: 0)
        entry = ApplicationEntry(text: "Editor.app;test.fixture.editor")
        _ = try entry.apply(to: &rule, using: lookup)
        precondition(entry.pending.isEmpty && rule.bundlePaths == [b.path])
        let file = b.appending(path: "Contents/MacOS/Editor")
        try RuleApplications.add(file, to: &rule)
        precondition(rule.applications.contains(.executable(file.path)))
        do {
            try RuleApplications.add(root, to: &rule)
            preconditionFailure("Directory accepted as executable")
        } catch SourceIssue.invalid { }
        let legacy = ["worker?", "id:literal", "old.app", "a.b.c", "cli;test", "a\"b", "=literal"]
        rule.processes += legacy
        rule.processPatterns = ["helper*"]
        var editor = ApplicationEntry(text: ApplicationEntry.contents(rule))
        let original = rule
        let legacyReport = RuleInputReport(editor, rule: rule)
        precondition(legacyReport.issue == nil && legacyReport.details == rule.applications.map(\.summary))
        var mixed = ApplicationEntry(text: "  cli; CLI\n\nworker?  ")
        var mixedRule = PersonalRule()
        try mixed.insert([b], into: &mixedRule)
        precondition(mixed.text == "  cli; CLI\n\nworker?  \n" + b.path)
        let unchanged = try editor.apply(to: &rule, using: lookup)
        precondition(!unchanged && rule == original)
        editor.text += "\nnew-cli; NEW-CLI"
        let changed = try editor.apply(to: &rule, using: lookup)
        precondition(!changed && rule.processes == original.processes + ["new-cli"])
        precondition(rule.bundleIdentifiers == original.bundleIdentifiers && rule.processPatterns == ["helper*"])
        editor.text = "new-cli; broken**"
        let beforeError = rule
        do {
            _ = try editor.apply(to: &rule, using: lookup)
            preconditionFailure("Invalid pattern accepted")
        } catch SourceIssue.invalid { }
        precondition(rule == beforeError)
        editor.text = "helper*"
        try editor.insert([b, b], into: &rule)
        _ = try editor.apply(to: &rule, using: lookup)
        precondition(rule.applications == [.bundle(b.path), .namePattern("helper*")])
        editor.remove(.bundle(b.path), from: &rule)
        precondition(editor.text == "helper*")
        editor.text = ""
        _ = try editor.apply(to: &rule, using: lookup)
        precondition(rule.applications.isEmpty && rule.bundleIdentifiers == nil)
        print("通过应用包定位、候选消歧、路径失效和文件添加检查")
    }

    static func applicationIconSizing() {
        func icon(inset: CGFloat) -> NSImage {
            NSImage(size: NSSize(width: 64, height: 64), flipped: false) { bounds in
                NSColor.black.withAlphaComponent(0.15).setFill()
                bounds.fill()
                NSColor.white.setFill()
                bounds.insetBy(dx: inset, dy: inset).fill()
                return true
            }
        }
        // Check the rendered result, including the fixed layout slot, at both
        // connection densities, inspector, overview, rule and About sizes.
        for inset: CGFloat in [0, 4, 6, 32] {
            let artwork = ApplicationIconArtwork(icon(inset: inset))
            for size: CGFloat in [17, 22, 26, 48, 24, 34, 60, 64, 88] {
                let renderer = ImageRenderer(content: artwork.view(size: size))
                renderer.scale = 4
                guard let output = renderer.cgImage else { preconditionFailure("Missing icon") }
                let side = Int(size * renderer.scale)
                precondition(output.width == side && output.height == side)
                let pixels = NSBitmapImageRep(cgImage: output)
                let visible = (0..<side).count { x in
                    (pixels.colorAt(x: x, y: side / 2)?.alphaComponent ?? 0) >= 0.5
                }
                let expected = inset == 0 ? size : inset == 32 ? 0 : size * 62 / 64
                precondition(abs(CGFloat(visible) / renderer.scale - expected) <= 0.5, "Unexpected icon width at \(size) pt, inset \(inset): \(visible) pixels")
            }
        }
        print("通过应用图标透明边距、阴影与贴边图标尺寸检查")
    }

    static func ruleGlyphs() {
        var rule = PersonalRule()
        rule.ports = "22"
        rule.exit = .direct
        precondition(RuleGlyph(rule) == .port)
        for address in ["192.0.2.12", "2001:db8::1", "192.0.2.0/24", "2001:db8::/32"] {
            rule.addresses = [address, "login.example.org"]
            precondition(RuleGlyph(rule) == .network)
        }
        for address in ["*.example.org", "login.example.org"] {
            rule.addresses = [address, "192.0.2.12"]
            precondition(RuleGlyph(rule) == .domain)
        }
        rule.processes = ["worker"]
        precondition(RuleGlyph(rule) == .process)
        rule.bundlePaths = ["/Applications/Editor.app"]
        precondition(RuleGlyph(rule) == .application("/Applications/Editor.app"))
        rule.exit = .reject
        precondition(RuleGlyph(rule) == .reject)
    }

    static func batchInput() throws {
        let lookup = RuleApplications(running: { [] }, byID: { _ in [] }, installed: { [] })
        var rule = PersonalRule()
        var apps = ApplicationEntry(text: "Cursor; Google Chrome；Safari\r\nCode Helper*; language_server_*")
        let report = RuleInputReport(apps, rule: rule)
        precondition(report.issue == nil && report.summary == "5 项 · 3 个进程名 · 2 个通配")
        let review = try apps.apply(to: &rule, using: lookup)
        precondition(review && report.details == rule.applications.map(\.summary))
        apps.text = "worker?; =worker*\n；\n/opt/node/*/bin/node; \"a;b\""
        let checked = RuleInputReport(apps, rule: rule)
        precondition(checked.issue == nil && checked.details.count == 4)
        _ = try apps.apply(to: &rule, using: lookup)
        precondition(rule.processes == ["worker*", "a;b"])
        precondition(rule.processPatterns == ["worker?", "/opt/node/*/bin/node"])
        for bad in [" ; ；", "bad**", "a; \"unclosed"] {
            precondition(RuleInputReport(ApplicationEntry(text: bad), rule: rule).issue != nil)
        }
        let values = "*.example.org; example.org；192.0.2.0/24\r\n::1; EXAMPLE.org"
        precondition(RuleInputReport.addresses(values) == ["*.example.org", "example.org", "192.0.2.0/24", "::1"])
        let addresses = RuleInputReport(hosts: values)
        precondition(addresses.issue == nil && addresses.summary == "4 项 · 1 个通配域名 · 1 个精确域名 · 1 个网段 · 1 个IP")
        precondition(RuleInputReport(hosts: ";；\n").issue != nil)
        precondition(RuleInputReport(hosts: "example.org; https://bad.example.org").issue?.hasPrefix("第 2 项") == true)
        precondition(RuleInputReport(hosts: "").issue == nil)
        let batch = (1...300).map { "host\($0).example.org" }
        precondition(RuleInputReport.addresses(batch.joined(separator: ";\n")) == batch)
        print("通过分号、换行、通配、字面量、地址批量识别与校验检查")
    }

    static func ruleChanges() throws {
        var first = PersonalRule()
        first.name = "范围"
        first.addresses = ["*.example.org", "example.net"]
        first.exit = .direct
        var second = first.copy()
        second.addresses = ["api.example.org"]
        let third = second.copy()
        let rows = [first, second, third]
        precondition(RuleCoverage.warnings(rows)[second.id]?.complete == true)
        let moved = RuleMove.target(first.id).apply(to: rows, id: second.id)!
        precondition(moved == [second, first, third] && RuleCoverage.warnings(moved)[second.id] == nil)
        precondition(RuleMove.previous.apply(to: rows, id: second.id) == moved)
        precondition(RuleMove.next.apply(to: moved, id: second.id) == rows)
        precondition(RuleMove.first.apply(to: rows, id: first.id) == nil)
        precondition(RuleMove.last.apply(to: rows, id: first.id) == [second, third, first])
        precondition(RuleMove.target(third.id).apply(to: rows, id: first.id) == [second, third, first])
        precondition(RuleMove.next.apply(to: rows, id: third.id) == nil)
        do {
            _ = try RuleCondition.address(0).replacing(in: second, with: nil)
            preconditionFailure("Removed the last constraint")
        } catch SourceIssue.invalid { }
        var list = PersonalRule.blocklist(named: "示例规则")
        list.addresses = ["example.org"]
        var group = PersonalRule()
        group.name = "示例规则组"
        group.exit = .direct
        group.members = [first, second]
        let grouped = [list, group, third]
        precondition(RuleMove.next.apply(to: grouped, id: group.id) == [list, third, group])
        let reordered = RuleMove.target(first.id).apply(to: grouped, id: second.id)!
        precondition(reordered[1].members == [second, first])
        precondition(RuleMove.next.apply(to: grouped, id: second.id) == nil)
        precondition(RuleMove.target(third.id).apply(to: grouped, id: first.id) == nil)
        precondition(RuleMove.target(first.id).apply(to: grouped, id: third.id) == nil)
        let pinned = [list] + rows
        for move in [RuleMove.first, .previous, .next, .last, .target(second.id)] {
            precondition(move.apply(to: pinned, id: list.id) == nil)
        }
        precondition(RuleMove.previous.apply(to: pinned, id: first.id) == nil)
        precondition(RuleMove.target(list.id).apply(to: pinned, id: third.id) == nil)
        precondition(RuleMove.first.apply(to: pinned, id: second.id) == [list] + moved)
        precondition(RuleMove.target(first.id).apply(to: pinned, id: third.id) == [list, third, first, second])
        precondition(RuleMove.last.apply(to: pinned, id: first.id) == [list, second, third, first])
        let cleared = try RuleCondition.address(0).replacing(in: list, with: nil)
        precondition(cleared.isEmptyBlocklist && cleared.issue == nil && !cleared.participatesInRouting)
        let refilled = try RuleCondition.address(nil).replacing(in: cleared, with: list)
        precondition(refilled == list && refilled.participatesInRouting)
        try first.addApplication(.bundle("/Applications/Test.app"), identifier: "org.example.test")
        try first.addApplication(.name("literal?"))
        try first.addApplication(.namePattern("helper*"))
        let address = RuleCondition.address(0)
        var draft = try address.draft(in: first)
        draft.addresses = ["example.org", "192.0.2.0/24"]
        let edited = try address.replacing(in: first, with: draft)
        precondition(edited.addresses == draft.addresses + ["example.net"] && edited.applications == first.applications)
        let reduced = try RuleCondition.application(2).replacing(in: edited, with: nil)
        precondition(reduced.applications == Array(first.applications.prefix(2)) && reduced.bundleIdentifiers == first.bundleIdentifiers)
        let removed = try RuleCondition.application(0).replacing(in: reduced, with: nil)
        precondition(removed.bundleIdentifiers == nil && removed.applications == [.name("literal?")])
        print("通过规则调序、遮挡重算、单项编辑和最后条件保护检查")
    }
}
