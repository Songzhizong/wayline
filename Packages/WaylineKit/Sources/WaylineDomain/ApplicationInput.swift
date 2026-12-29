import Foundation

extension PersonalRule {
    /// Parsed only for fresh user input. Lookup requests must resolve to an explicit bundle path.
    public enum ApplicationInput: Equatable, Sendable {
        case condition(Application)
        case bundleName(String)
        case identifier(String)

        public static func parse(_ text: String) throws -> [Self] {
            var inputs = [Self]()
            var token = ""
            var closing: Character?
            var closed = false
            func finish() throws {
                let value = token.trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { inputs.append(try classify(value)) }
                else if closed { throw SourceIssue.invalid(String(localized: "引号中的应用条件不能为空。", table: "Rules")) }
                token = ""
                closed = false
            }
            for ch in text {
                if let end = closing {
                    if ch == end { closing = nil; closed = true }
                    else if ch.isNewline { throw SourceIssue.invalid(String(localized: "请检查应用条件的引号是否配对。", table: "Rules")) }
                    else { token.append(ch) }
                } else if ch.isNewline || ch == ";" || ch == "；" {
                    try finish()
                } else if closed {
                    if !ch.isWhitespace { throw SourceIssue.invalid(String(localized: "请用分号或换行分隔应用条件。", table: "Rules")) }
                } else if ch == "\"" || ch == "“" {
                    guard token.trimmingCharacters(in: .whitespaces).isEmpty else {
                        throw SourceIssue.invalid(String(localized: "双引号应包住整个应用条件。", table: "Rules"))
                    }
                    closing = ch == "“" ? "”" : ch
                } else if ch == "”" {
                    throw SourceIssue.invalid(String(localized: "请检查应用条件的引号是否配对。", table: "Rules"))
                } else { token.append(ch) }
            }
            guard closing == nil else { throw SourceIssue.invalid(String(localized: "请检查应用条件的引号是否配对。", table: "Rules")) }
            try finish()
            guard !inputs.isEmpty else { throw SourceIssue.invalid(String(localized: "请填写应用条件或清空输入框。", table: "Rules")) }
            return inputs
        }

        private static func classify(_ text: String) throws -> Self {
            let exact = text.hasPrefix("=")
            let value = exact ? String(text.dropFirst()) : text
            guard !value.isEmpty, !SourcePrivacy.sensitive(value), !value.contains("\0") else {
                throw SourceIssue.invalid(String(localized: "请检查应用条件，移除空项和敏感信息。", table: "Rules"))
            }
            let path = value.hasPrefix("/")
            let item: Application
            if exact {
                item = path ? .executable(value) : .name(value)
            } else if value.contains("*") || value.contains("?") {
                item = path ? .pathPattern(value) : .namePattern(value)
            } else if !value.hasPrefix("id:") && value.lowercased().hasSuffix(".app") {
                if path { item = .bundle(value) }
                else {
                    guard !value.contains("/") else { throw SourceIssue.invalid(String(localized: "请填写应用包名称或完整路径。", table: "Rules")) }
                    return .bundleName(value)
                }
            } else if !path && (value.hasPrefix("id:") || (value.split(separator: ".").count >= 3 &&
                        !value.lowercased().hasSuffix(".exe") && !value.contains(" "))) {
                let id = value.hasPrefix("id:") ? String(value.dropFirst(3)) : value
                guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || ".-_".contains($0) }) else {
                    throw SourceIssue.invalid(String(localized: "请检查 Bundle ID。精确进程名可在开头加 =。", table: "Rules"))
                }
                return .identifier(id)
            } else { item = path ? .executable(value) : .name(value) }
            try item.validate()
            return .condition(item)
        }
    }

    /// Returns whether this condition was added. Rebinding an existing bundle
    /// can update its identifier without adding another condition.
    @discardableResult
    public mutating func addApplication(_ item: Application, identifier: String? = nil) throws -> Bool {
        try item.validate()
        switch item {
        case .bundle(let path):
            let added = bundlePaths?.contains(path) != true
            if added { bundlePaths = (bundlePaths ?? []) + [path] }
            if let identifier {
                var ids = bundleIdentifiers ?? [:]
                ids[path] = identifier
                bundleIdentifiers = ids
            }
            return added
        case .namePattern(let name):
            let key = name.lowercased()
            guard processPatterns?.contains(where: { $0.lowercased() == key }) != true else { return false }
            processPatterns = (processPatterns ?? []) + [name]
        case .pathPattern(let path):
            guard processPatterns?.contains(path) != true else { return false }
            processPatterns = (processPatterns ?? []) + [path]
        case .executable, .name:
            let key = item.value.lowercased()
            guard !processes.contains(where: { $0.lowercased() == key }) else { return false }
            processes.append(item.value)
        }
        return true
    }

    public mutating func removeApplication(at index: Int) {
        let count = bundlePaths?.count ?? 0
        guard applications.indices.contains(index) else { return }
        if index < count { bundlePaths?.remove(at: index) }
        else if index < count + processes.count { processes.remove(at: index - count) }
        else { processPatterns?.remove(at: index - count - processes.count) }
        let retained = Set((bundlePaths ?? []) + processes)
        bundleIdentifiers = bundleIdentifiers?.filter { retained.contains($0.key) }
    }
}
