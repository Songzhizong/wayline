import Foundation
import WaylineDomain

/// The configuration compiler supplies resolved names and the default tail. A missing
/// required exit must never turn into a fall-through rule.
public struct RulePlan: Sendable {
    public let personal: [PersonalRule]
    public let mode: RoutingMode
    /// Keep the intended group ID, not a guessed final node. A missing global target cannot fall through.
    public let globalTarget: String?
    public init(_ rules: [PersonalRule], paused: Bool, mode: RoutingMode, global: GlobalRoute? = nil) {
        if mode == .global, let global, global.canCompile(global.target) { globalTarget = global.target }
        else { globalTarget = nil }
        personal = paused ? [] : PersonalRuleSet.prioritizingBlocklist(rules).resolvedRules.filter(\.participatesInRouting)
        self.mode = mode
    }

    public enum Tail: Equatable, Sendable {
        case configuration, global, direct
    }
    public var tail: Tail {
        switch mode {
        case .rule: .configuration
        case .global: .global
        case .direct: .direct
        }
    }
}
