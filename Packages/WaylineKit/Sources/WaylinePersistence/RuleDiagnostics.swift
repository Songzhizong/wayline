import WaylineDomain
import Yams

/// Inspect each effective rule during reference indexing. Limit notices, not validation.
struct RuleDiagnostics {
    private let choices: RuleChoices
    private var edges = [String: Set<String>]()
    private var errors = 0
    private var firstError = ""

    init(_ document: SourceDocument) { choices = RuleChoices(document) }

    mutating func record(_ rule: ParsedRule, index: Int?, sub: String?, in doc: inout SourceDocument) {
        let issue = choices.issue(rule)
        if let index {
            doc.resources[.rules]?[index].ruleIssue = issue
            if !doc.hiddenNames.isEmpty && (doc.hiddenNames.contains(rule.target) || !doc.hiddenNames.isDisjoint(with: rule.providers)) {
                doc.resources[.rules]?[index].title = "••••"
            }
            if doc[.rules][index].title != "••••", rule.targetRange != nil {
                doc.resources[.rules]?[index].ruleSummary = (rule.payload, rule.target)
            }
        } else if let sub, rule.type == "SUB-RULE" {
            edges[sub, default: []].insert(rule.target)
        }
        if let issue {
            doc.errors.insert(.rule(sub ?? "", rule.raw))
            errors += 1
            if errors == 1 { firstError = (index.map { String(localized: "规则 #\($0 + 1)", table: "Subscriptions") } ?? String(localized: "子规则")) + " · " + issue }
        }
    }

    mutating func finish(_ doc: inout SourceDocument, root: Node) {
        if errors > 0 {
            doc.ruleErrors.append(errors > 1 ? String(localized: "\(firstError)（共 \(errors) 条异常规则）", table: "Subscriptions") : firstError)
        }
        if let sub = root["sub-rules"], sub.mapping == nil || sub.mapping?.contains(where: { $0.key.string == nil || $0.value.sequence == nil }) == true {
            doc.errors.insert(.subrules("format"))
            doc.ruleErrors.append(String(localized: "子规则需要按名称定义规则列表。", table: "Subscriptions"))
        }
        // Traverse from zero-indegree definitions without recursion on source-controlled chains.
        var incoming = [String: Int]()
        for name in doc.subRuleNames { incoming[name] = 0 }
        for names in edges.values {
            for name in names where incoming[name] != nil { incoming[name, default: 0] += 1 }
        }
        var roots = incoming.compactMap { $0.value == 0 ? $0.key : nil }
        while let name = roots.popLast() {
            incoming[name] = nil
            for next in edges[name] ?? [] where incoming[next] != nil {
                incoming[next, default: 0] -= 1
                if incoming[next] == 0 { roots.append(next) }
            }
        }
        if !incoming.isEmpty {
            doc.errors.insert(.subrules("cycle"))
            doc.ruleErrors.append(String(localized: "子规则存在循环调用，请检查原始配置。", table: "Subscriptions"))
        }
    }
}
