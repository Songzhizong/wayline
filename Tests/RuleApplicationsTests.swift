import SwiftUI
import WaylineDomain

// Run with Scripts/test-rule-applications.sh. Only temporary bundles are inspected.
@main @MainActor
private struct RuleApplicationsTests {
    static func main() throws {
        ruleGlyphs()
        applicationIconSizing()
        try ruleChanges()
        try groupPresets()
        try ruleTransfers()
        try batchInput()
        try listEditing()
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
        let c = try fixture("C")
        editor.batch = true
        editor.text = "\(c.path);\"=cli;test\"；\(b.path);helper*"
        precondition(editor.pickerLines(for: rule).contains(ApplicationEntry.line(.bundle(c.path))))
        editor.remove(.bundle(c.path), from: &rule)
        try editor.insert([c], into: &rule, requireApp: true)
        editor.remove(.bundle(c.path), from: &rule)
        _ = try editor.apply(to: &rule, using: lookup)
        precondition(rule.bundlePaths == [b.path] && rule.bundleIdentifiers == [b.path: id])
        precondition(rule.processes == ["cli;test"] && rule.processPatterns == ["helper*"])
        editor.text = "\"unfinished"
        try editor.insert([c], into: &rule, requireApp: true)
        editor.remove(.bundle(c.path), from: &rule)
        precondition(editor.text == "\"unfinished" && RuleInputReport(editor, rule: rule).issue != nil)
        print("通过应用包定位、候选消歧、路径失效和文件添加检查")
    }

    static func ruleTransfers() throws {
        var one = PersonalRule()
        one.name = "one"
        one.ports = "443"
        var two = PersonalRule()
        two.ports = "80"
        two.enabled = false
        var first = PersonalRule()
        first.enabled = false
        first.members = [one, two]
        first.exit = .direct
        var second = PersonalRule()
        second.exit = .defaultProxy
        second.members = []
        let rows = [first, second]
        let revision = UUID()
        let separate = RuleTransfer(revision: revision, rule: one, exit: .reject)
        let moved = try separate.applying(to: rows)
        precondition(moved.map(\.id) == [first.id, one.id, second.id])
        precondition(!moved[1].enabled && moved[1].exit == .reject)
        precondition(moved[0].members == [first.members[1]] && rows[0] == first)
        let transfer = RuleTransfer(revision: revision, rule: one, destination: second.id)
        let switched = try transfer.applying(to: rows)
        precondition(switched[1].members[0].enabled && switched[1].members[0].exit == .defaultProxy)
        let whole = RuleTransfer(revision: revision, rule: first, exit: .reject)
        let changed = try whole.applying(to: rows)
        precondition(changed[0].members.allSatisfy { $0.exit == .reject })
        precondition(changed[0].members.map(\.enabled) == [true, false] && !changed[0].enabled)
        precondition((try? separate.applying(to: [second])) == nil)
        precondition((try? transfer.applying(to: [first])) == nil)
    }

    static func groupPresets() throws {
        let fixture = """
        {"version":1,"revision":"\(UUID())","entries":{
          "a":[{"type":"domainSuffix","value":"example.org"}],
          "b":[{"type":"domain","value":"example.net"}]
        }}
        """
        let library = try JSONDecoder().decode(RoutingServices.self, from: Data(fixture.utf8))
        var empty = PersonalRule()
        empty.members = []
        try empty.addPreset("Preset", ids: ["a"], from: library)
        precondition(empty.name == "Preset" && !empty.enabled && empty.exit == nil && empty.issue != nil)
        empty.exit = .unassigned
        precondition(empty.issue == nil)
        var group = PersonalRule()
        group.members = []
        group.exit = .direct
        try group.addPreset("First", ids: ["b"], from: library)
        precondition(group.exit == .direct && group.enabled)
        group.members[0].enabled = false
        group.members[0].ports = "443"
        group.name = "Example"
        let first = group.members[0]
        try group.addPreset("Second", ids: ["a", "b"], from: library)
        precondition(group.name == "Example" && group.exit == .direct && group.enabled)
        precondition(group.members.map(\.serviceIDs) == [["b"], ["a"]] && group.members[0] == first)
        precondition(group.missingPresetServices(["a", "b"]).isEmpty && group.pureServiceIDs == ["a"])
        try group.appendServices(["b"], from: library)
        precondition(group.memberCount == 3 && group.members[0] == first && group.members[2].ports.isEmpty)
    }

    static func listEditing() throws {
        let suggestions: [RuleAddressRange] = [.exact("login.example.org"), .subdomains("example.org"),
                                              .entireDomain("example.org"), .exact("192.0.2.12")]
        var connection = RuleAddressInput(text: "+.login.example.org\nexample.net")
        precondition(connection.canReplaceFirst(in: suggestions))
        connection.replaceFirst(with: suggestions[2])
        precondition(connection.rows == ["+.example.org", "example.net"])
        connection.replaceFirst(with: suggestions[3])
        precondition(connection.rows == ["192.0.2.12", "example.net"])
        connection.edit(0)
        connection.update("other.example.org")
        precondition(!connection.canReplaceFirst(in: suggestions))
        connection.confirm()
        precondition(!connection.canReplaceFirst(in: suggestions))
        connection.text = "login.example.org;invalid host"
        precondition(!connection.canReplaceFirst(in: suggestions))
        var wildcard = RuleAddressInput(text: "*.example.net")
        wildcard.edit(0)
        wildcard.update("example.org;+.example.net")
        precondition(wildcard.batch && wildcard.rows == ["example.org", "+.example.net"])
        var input = RuleAddressInput(text: "login.example.org\n*.example.net\n192.0.2.12")
        input.edit(1)
        precondition(input.prefix == "*." && input.value == "example.net")
        input.prefix = "+."
        precondition(input.current == "login.example.org\n+.example.net\n192.0.2.12")
        input.editing = nil
        precondition(input.rows[1] == "*.example.net")
        input.edit(1)
        input.update("2001:db8::1")
        input.confirm()
        precondition(input.rows[1] == "2001:db8::1")
        input.edit(0)
        input.update("")
        precondition(input.issue != nil)
        input.confirm()
        precondition(input.editing == 0 && input.rows.first == "login.example.org")
        input.update("login.example.org；+.example.org\n*.example.org;LOGIN.example.org")
        precondition(input.batch && input.editing == nil)
        input.confirm()
        precondition(input.rows == ["login.example.org", "+.example.org", "*.example.org", "2001:db8::1", "192.0.2.12"])
        input.remove(2)
        precondition(input.rows[2] == "2001:db8::1")
        let many = (1...600).map { "t\($0).example.org" }
        var addresses = RuleAddressInput(text: many.joined(separator: "\n"))
        addresses.edit(many.count)
        addresses.update("t600.example.org")
        precondition(addresses.report.items == many)
        addresses.update("https://bad.example.org")
        precondition(addresses.issue != nil && addresses.rows == many)
        addresses.editing = nil
        precondition(addresses.issue == nil && addresses.report.items == many)
        addresses.edit(many.count - 1)
        addresses.prefix = "+."
        precondition(addresses.report.items.last == "+.t600.example.org" && addresses.rows == many)
        addresses.confirm()
        precondition(addresses.rows.last == "+.t600.example.org")
        addresses.showBatch()
        addresses.text = "login.example.org; bad host"
        precondition(addresses.issue != nil)
        addresses.text = "login.example.org;LOGIN.example.org"
        addresses.confirm()
        precondition(addresses.issue == nil && addresses.rows == ["login.example.org"])
        var rule = PersonalRule()
        rule.processes = ["worker?", "old.app", "cli;test"]
        rule.processPatterns = ["worker*"]
        var apps = ApplicationEntry(text: ApplicationEntry.contents(rule))
        try apps.showList(for: rule)
        let original = apps.text
        apps.editing = .init(lines: apps.lines, index: 3, value: "worker*")
        apps.replaceLine("worker**")
        precondition(RuleInputReport(apps, rule: rule).issue != nil)
        apps.cancelLine()
        precondition(apps.text == original)
        apps.editing = .init(lines: apps.lines, index: 3, value: "worker*")
        apps.replaceLine("")
        precondition(RuleInputReport(apps, rule: rule).issue != nil)
        apps.cancelLine()
        apps.editing = .init(lines: apps.lines, index: 3, value: "worker*")
        apps.replaceLine("helper*")
        try apps.showList(for: rule)
        let inputs = try apps.inputs(for: rule)
        precondition(inputs == [.condition(.name("worker?")), .condition(.name("old.app")),
                                .condition(.name("cli;test")), .condition(.namePattern("helper*"))])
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
        var repeated = ApplicationEntry(text: "cli;CLI;worker*;WORKER*;/opt/Tool/*;/opt/tool/*")
        let distinct = RuleInputReport(repeated, rule: rule)
        precondition(distinct.details.count == 4 && distinct.issue == nil)
        try repeated.showList(for: rule)
        precondition(repeated.lines == ["cli", "worker*", "/opt/Tool/*", "/opt/tool/*"])
        _ = try repeated.apply(to: &rule, using: lookup)
        precondition(distinct.details == rule.applications.map(\.summary))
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
        var copy = group.copy()
        copy.enabled = false
        precondition(copy.id != group.id && copy.exit == group.exit)
        precondition(copy.members.count == 2 && Set(copy.members.map(\.id)).isDisjoint(with: group.members.map(\.id)))
        precondition(copy.members[0].participates(in: nil) && !copy.members[0].participates(in: copy))
        var duplicates = [group, third]
        try duplicates.storeRule(copy, after: group.id)
        precondition(duplicates == [group, copy, third] && !duplicates.resolvedRules[2].enabled)
        let grouped = [list, group, third]
        precondition(RuleMove.next.apply(to: grouped, id: group.id) == [list, third, group])
        let reordered = RuleMove.target(first.id).apply(to: grouped, id: second.id)!
        precondition(reordered[1].members == [second, first])
        precondition(RuleMove.next.apply(to: grouped, id: second.id) == nil)
        precondition(RuleMove.target(third.id).apply(to: grouped, id: first.id) == nil)
        precondition(RuleMove.target(first.id).apply(to: grouped, id: third.id) == nil)
        let peer = RulePromotion(second.id, before: first.id, in: grouped)!
        precondition(peer.withinGroup && peer.moving.id == second.id && peer.before.id == first.id)
        precondition(RulePromotion(first.id, before: second.id, in: grouped) == nil)
        precondition(RulePromotion(second.id, before: list.id, in: grouped) == nil)
        precondition(RulePromotion(third.id, before: list.id, in: grouped) == nil)
        precondition(RulePromotion(group.id, before: first.id, in: grouped) == nil)
        let top = RulePromotion(third.id, before: first.id, in: grouped)!
        precondition(!top.withinGroup && top.before.id == group.id && top.moving.id == third.id)
        var other = PersonalRule()
        other.name = "示例规则组 B"
        other.exit = .reject
        other.members = [third]
        let both = [list, group, other]
        let across = RulePromotion(third.id, before: second.id, in: both)!
        precondition(!across.withinGroup && across.moving.id == other.id && across.before.id == group.id)
        let after = RuleMove.target(across.before.id).apply(to: both, id: across.moving.id)
        precondition(after == [list, other, group] && after?.rule(id: third.id)?.exit == .reject)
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
