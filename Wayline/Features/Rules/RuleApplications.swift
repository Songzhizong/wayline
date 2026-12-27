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
    var text = ""
    var pending = [Pending]()
    var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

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
        return result
    }

    mutating func insert(_ urls: [URL], into rule: inout PersonalRule, requireApp: Bool = false) throws {
        var additions = PersonalRule()
        for url in urls { try RuleApplications.add(url, to: &additions, requireApp: requireApp) }
        var next = rule
        var values = Set(lines)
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
        if let index = rule.applications.firstIndex(of: item) { rule.removeApplication(at: index) }
        text = lines.filter { $0 != Self.line(item) }.joined(separator: "\n")
    }

    /// Reuse unchanged lines verbatim, including legacy scopes, unavailable bundles and their identities.
    /// Resolve only new entries. Publish the edited batch after the entire input parses successfully.
    @MainActor mutating func apply(to rule: inout PersonalRule, using apps: RuleApplications) throws -> Bool {
        if text == Self.contents(rule) { return false }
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
        summary = String(localized: "任意地址 · 支持域名、IP 和网段，用分号或换行分隔", table: "Rules")
        let items = Self.addresses(hosts)
        guard !items.isEmpty else {
            if !hosts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issue = String(localized: "条件不能只含分隔符。如需匹配任意值，请清空整栏。", table: "Rules")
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
