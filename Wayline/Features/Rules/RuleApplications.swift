import AppKit
import WaylineDomain

/// Consult Launch Services on demand. Bundle IDs never participate in rule generation.
struct RuleApplications: Sendable {
    var running: @MainActor @Sendable () -> [URL]
    var byID: @MainActor @Sendable (String) -> [URL]
    var installed: @MainActor @Sendable () -> [URL]

    static let system = Self(running: {
        NSWorkspace.shared.runningApplications.compactMap { app in
            app.activationPolicy == .regular ? app.bundleURL : nil
        }
    }, byID: { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }, installed: {
        let files = FileManager.default
        let roots = files.urls(for: .applicationDirectory, in: .allDomainsMask)
        return (roots + roots.map { $0.appending(path: "Utilities") }).flatMap {
            (try? files.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }.filter { $0.pathExtension.lowercased() == "app" }
    })

    static func bundle(_ url: URL) -> Bundle? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: url), let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return bundle
    }

    static func available(_ path: String, id: String?) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard url.resolvingSymlinksInPath().path.utf8.elementsEqual(path.utf8),
              let app = bundle(url) else { return false }
        return id == nil || app.bundleIdentifier == id
    }

    static func candidates(_ urls: [URL], id: String? = nil) -> [URL] {
        var seen = Set<String>()
        return urls.filter(\.isFileURL).map { $0.resolvingSymlinksInPath() }.filter {
            seen.insert($0.path).inserted && available($0.path, id: id)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func add(_ url: URL, to rule: inout PersonalRule, requireApp: Bool = false) throws {
        guard url.isFileURL else { throw SourceIssue.invalid(String(localized: "请拖入本地应用或可执行文件。", table: "Rules")) }
        let file = url.resolvingSymlinksInPath()
        if requireApp || file.pathExtension.lowercased() == "app" {
            guard let app = bundle(file) else { throw SourceIssue.invalid(String(localized: "请选择有效的 .app 应用包。", table: "Rules")) }
            try rule.addApplication(.bundle(file.path), identifier: app.bundleIdentifier)
        } else {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isExecutableFile(atPath: file.path) else {
                throw SourceIssue.invalid(String(localized: "请拖入应用包或有执行权限的文件。", table: "Rules"))
            }
            try rule.addApplication(.executable(file.path))
        }
    }
}

struct ApplicationEntry {
    struct Pending: Identifiable {
        let id = UUID()
        let label: String
        let choices: [URL]
    }
    struct Line {
        let lines: [String]
        let index: Int
        var value: String
    }
    var editing: Line?
    var batch = false
    var text = ""
    var pending = [Pending]()
    var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    mutating func replaceLine(_ value: String) {
        guard var line = editing else { return }
        line.value = value
        editing = line
        var next = line.lines
        next[line.index] = value
        text = next.joined(separator: "\n")
    }

    mutating func cancelLine() {
        if let editing { text = editing.lines.joined(separator: "\n") }
        editing = nil
    }

    mutating func showList(for rule: PersonalRule) throws {
        text = try conditionLines(for: rule).joined(separator: "\n")
        editing = nil
        batch = false
    }

    // Keep incomplete batch text editable. Only complete conditions can be split safely.
    func pickerLines(for rule: PersonalRule) -> [String] {
        if batch, let parsed = try? conditionLines(for: rule) { return parsed }
        return lines
    }

    private func conditionLines(for rule: PersonalRule) throws -> [String] {
        try inputs(for: rule).map { item in
            switch item {
            case .condition(let app): Self.line(app)
            case .bundleName(let name): name.contains(";") || name.contains("；") ? "\"" + name + "\"" : name
            case .identifier(let id): "id:" + id
            }
        }
    }

    // Explicitly mark literals that would otherwise turn into a pattern or a bundle lookup.
    static func line(_ item: PersonalRule.Application) -> String {
        var value = item.value
        switch item {
        case .executable, .name:
            if (try? PersonalRule.ApplicationInput.parse(value)) != [.condition(item)] {
                value = "=" + value
            }
        default: break
        }
        if value.contains(";") || value.contains("；") { return "\"" + value + "\"" }
        return value
    }

    static func contents(_ rule: PersonalRule) -> String {
        rule.applications.map(line).joined(separator: "\n")
    }

    var lines: [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Recognition and submission must interpret legacy literals identically.
    func inputs(for rule: PersonalRule) throws -> [PersonalRule.ApplicationInput] {
        if let editing { _ = try PersonalRule.ApplicationInput.parse(editing.value) }
        var known: [String: PersonalRule.Application] = [:]
        for item in rule.applications { known[Self.line(item)] = item }
        var result = [PersonalRule.ApplicationInput]()
        for line in lines {
            if let item = known[line] {
                result.append(.condition(item))
            } else if !line.allSatisfy({ $0.isWhitespace || $0 == ";" || $0 == "；" }) {
                result += try PersonalRule.ApplicationInput.parse(line)
            }
        }
        if result.isEmpty && !empty { throw SourceIssue.invalid(String(localized: "请填写应用条件或清空输入框。", table: "Rules")) }
        // Keep the order of the editor. Only the library decides which
        // conditions are equivalent. Bundle lookups still wait for submission.
        guard result.count > 1, text != Self.contents(rule) else { return result }
        var distinct = PersonalRule()
        return try result.filter { input in
            guard case .condition(let item) = input else { return true }
            return try distinct.addApplication(item)
        }
    }

    mutating func insert(_ urls: [URL], into rule: inout PersonalRule, requireApp: Bool = false) throws {
        var additions = PersonalRule()
        for url in urls { try RuleApplications.add(url, to: &additions, requireApp: requireApp) }
        var next = rule
        var values = Set(pickerLines(for: rule))
        var updated = text
        for item in additions.applications {
            try next.addApplication(item, identifier: additions.bundleIdentifiers?[item.value])
            let line = Self.line(item)
            if values.insert(line).inserted {
                if !updated.isEmpty && updated.last?.isNewline != true { updated += "\n" }
                updated += line
            }
        }
        rule = next
        text = updated
    }

    mutating func remove(_ item: PersonalRule.Application, from rule: inout PersonalRule) {
        text = pickerLines(for: rule).filter { $0 != Self.line(item) }.joined(separator: "\n")
        if let index = rule.applications.firstIndex(of: item) { rule.removeApplication(at: index) }
    }

    /// Reuse unchanged lines verbatim, including legacy scopes, unavailable bundles and their identities.
    /// Resolve only new entries. Publish the edited batch after the entire input parses successfully.
    @MainActor mutating func apply(to rule: inout PersonalRule, using apps: RuleApplications) throws -> Bool {
        if editing == nil && text == Self.contents(rule) { return false }
        let known = rule.applications
        var next = rule
        next.bundlePaths = nil
        next.bundleIdentifiers = nil
        next.processes = []
        next.processPatterns = nil
        var unresolved = pending
        var index: [URL]?
        var review = false
        for input in try inputs(for: rule) {
            if case .condition(let item) = input, known.contains(item) {
                try next.addApplication(item, identifier: rule.bundleIdentifiers?[item.value])
                continue
            }
            let label: String
            let choices: [URL]
            switch input {
            case .condition(.bundle(let path)):
                label = path
                choices = RuleApplications.candidates([URL(fileURLWithPath: path)])
            case .condition(let item):
                try next.addApplication(item)
                switch item {
                case .pathPattern, .namePattern: review = true
                default: break
                }
                continue
            case .bundleName(let name):
                if index == nil { index = apps.installed() + apps.running() }
                label = name
                choices = RuleApplications.candidates((index ?? []).filter {
                    $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame
                })
            case .identifier(let id):
                label = id
                choices = RuleApplications.candidates(apps.byID(id), id: id)
            }
            review = true
            if choices.count == 1 {
                try RuleApplications.add(choices[0], to: &next, requireApp: true)
            } else if !unresolved.contains(where: { $0.label == label }) {
                unresolved.append(Pending(label: label, choices: choices))
            }
        }
        rule = next
        editing = nil
        pending = unresolved
        text = Self.contents(next)
        return review
    }
}

extension PersonalRule.Application {
    var scopeTitle: String {
        switch self {
        case .bundle: String(localized: "整个应用", table: "Rules")
        case .executable: String(localized: "可执行文件", table: "Rules")
        case .name: String(localized: "进程名")
        case .namePattern: String(localized: "进程名通配", table: "Rules")
        case .pathPattern: String(localized: "路径通配", table: "Rules")
        }
    }

    var summary: String { scopeTitle + " · " + value }
}

/// Parse without scanning installed applications on every keystroke.
struct RuleInputReport {
    var details: [String] = []
    private(set) var items: [String] = []
    var issue: String?
    var summary: String

    init(_ entry: ApplicationEntry, rule: PersonalRule) {
        summary = String(localized: "任意应用 · 支持进程名、路径和通配符，用分号或换行分隔", table: "Rules")
        do {
            let items = try entry.inputs(for: rule)
            var types: [String] = []
            for input in items {
                switch input {
                case .condition(let item):
                    details.append(item.summary)
                    switch item {
                    case .namePattern, .pathPattern: types.append(String(localized: "通配", table: "Rules"))
                    default: types.append(item.scopeTitle)
                    }
                case .bundleName(let value), .identifier(let value):
                    details.append(String(localized: "待定位应用 · ", table: "Rules") + value)
                    types.append(String(localized: "待定位应用", table: "Rules"))
                }
            }
            if !types.isEmpty { summary = Self.counts(types) }
        } catch SourceIssue.invalid(let message) { issue = message }
        catch { issue = String(localized: "请检查应用条件。", table: "Rules") }
    }

    static func addresses(_ text: String) -> [String] {
        var seen = Set<String>()
        return PersonalRule.values(text).filter { seen.insert($0.lowercased()).inserted }
    }

    init(hosts: String) {
        summary = String(localized: "支持域名、IP 和网段，用分号或换行分隔", table: "Rules")
        items = Self.addresses(hosts)
        guard !items.isEmpty else {
            if !hosts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issue = String(localized: "条件不能只含分隔符。请输入地址或清空整栏。", table: "Rules")
            }
            return
        }
        var check = PersonalRule()
        check.name = String(localized: "目标地址")
        check.exit = .direct
        check.addresses = items
        if let message = check.issue {
            for (index, value) in items.enumerated() {
                check.addresses = [value]
                if check.issue != nil {
                    issue = String(localized: "第 \(index + 1) 项 · ", table: "Rules") + message
                    return
                }
            }
        }
        summary = Self.counts(items.map { address in
            if address.contains("/") { return String(localized: "网段", table: "Rules") }
            if ServerRegion.isIP(address) { return "IP" }
            if address.hasPrefix("+.") { return String(localized: "域名后缀", table: "Rules") }
            return address.hasPrefix("*.") ? String(localized: "通配域名", table: "Rules") : String(localized: "精确域名", table: "Rules")
        })
    }

    private static func counts(_ types: [String]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for type in types {
            if counts[type] == nil { order.append(type) }
            counts[type, default: 0] += 1
        }
        return ([String(localized: "\(types.count) 项")] + order.map { String(localized: "\(counts[$0, default: 0]) 个\($0)", table: "Rules") }).joined(separator: " · ")
    }
}

/// A row is edited against the original list until it is confirmed. Saving and previewing
/// include the in-progress replacement, while cancelling leaves the entire input intact.
struct RuleAddressInput {
    // One parse per edit, shared by the fields, footer and match preview.
    var text: String {
        didSet { if text != oldValue { refresh() } }
    }
    var editing: Int? {
        didSet { if editing != oldValue { refresh() } }
    }
    private(set) var value = "" {
        didSet { if editing != nil && value != oldValue { refresh() } }
    }
    var prefix = "" {
        didSet { if editing != nil && prefix != oldValue { refresh() } }
    }
    var batch = false
    var collapsed: Bool
    private(set) var report: RuleInputReport
    // Keep the original rows while a replacement is pending. Array storage is
    // shared with the last confirmed report, even for a large batch.
    private(set) var rows: [String]

    init(text: String = "", collapsed: Bool = false) {
        self.text = text
        self.collapsed = collapsed
        report = RuleInputReport(hosts: text)
        rows = report.items
    }

    private mutating func refresh() {
        report = RuleInputReport(hosts: current)
        if editing == nil { rows = report.items }
    }

    var current: String {
        guard let editing else { return text }
        var result = rows
        let item = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = Self.isNetwork(item) ? item : prefix + item
        if result.indices.contains(editing) { result[editing] = replacement }
        else { result.append(replacement) }
        return result.joined(separator: "\n")
    }

    var issue: String? {
        if editing != nil && PersonalRule.values(value).isEmpty {
            return String(localized: "请输入目标地址。", table: "Rules")
        }
        return report.issue
    }

    static func isNetwork(_ value: String) -> Bool { value.contains("/") || ServerRegion.isIP(value) }
    static func scope(_ value: String) -> String {
        value.hasPrefix("*.") || value.hasPrefix("+.") ? String(value.prefix(2)) : ""
    }

    mutating func edit(_ index: Int) {
        let items = rows
        let raw = items.indices.contains(index) ? items[index] : ""
        prefix = Self.scope(raw)
        value = String(raw.dropFirst(prefix.count))
        editing = index
        collapsed = false
    }

    mutating func update(_ input: String) {
        if input.contains(where: { $0.isNewline || $0 == ";" || $0 == "；" }) {
            value = input
            prefix = ""
            showBatch()
            return
        }
        let scope = Self.scope(input)
        if !scope.isEmpty { prefix = scope }
        value = String(input.dropFirst(scope.count))
        if Self.isNetwork(value) { prefix = "" }
    }

    mutating func showBatch() {
        if editing != nil {
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = current }
            editing = nil
        }
        batch = true
        collapsed = false
    }

    mutating func confirm() {
        guard issue == nil else { return }
        let confirmed = report.items.joined(separator: "\n")
        editing = nil
        text = confirmed
        batch = false
    }

    // The connection shortcut replaces only the suggested row. If the user
    // changes that row to an unrelated target, it no longer belongs to us.
    func canReplaceFirst(in ranges: [RuleAddressRange]) -> Bool {
        guard editing == nil, report.issue == nil, let first = rows.first else { return false }
        let host = first.dropFirst(Self.scope(first).count)
        return ranges.contains { $0.editorAddress.dropFirst(Self.scope($0.editorAddress).count) == host }
    }

    mutating func replaceFirst(with range: RuleAddressRange) {
        let raw = range.editorAddress
        text = ([raw] + rows.dropFirst().filter { $0.caseInsensitiveCompare(raw) != .orderedSame }).joined(separator: "\n")
    }

    mutating func remove(_ index: Int) {
        var items = rows
        guard items.indices.contains(index) else { return }
        items.remove(at: index)
        text = items.joined(separator: "\n")
    }
}

extension RuleAddressRange {
    var editorAddress: String {
        switch self {
        case .exact(let host): host
        case .subdomains(let host): "*." + host
        case .entireDomain(let host): "+." + host
        }
    }
}

extension PersonalRule.ApplicationInput {
    var displayValue: String {
        switch self {
        case .condition(.bundle(let path)): URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        case .condition(let app): app.value
        case .identifier(let name), .bundleName(let name): name
        }
    }

    var kind: String {
        if case .condition(let app) = self { return app.scopeTitle }
        return String(localized: "待定位应用", table: "Rules")
    }
}
