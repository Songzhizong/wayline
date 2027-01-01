import Foundation
import WaylineApplication
import WaylineDomain

/// A single-use capability. Neither YAML nor ambient process arguments can widen it.
public struct TUNGrant: Equatable, Sendable {
    public enum Scope: Sendable {
        case dailyTUN
        #if DEBUG
        case singleTarget, dualTarget, scopedIPv4, defaultIPv4, checkDefault
        #endif
    }
    public let id: UUID
    public let scope: Scope
    public init(id: UUID, scope: Scope) {
        self.id = id
        self.scope = scope
    }
}

public enum CompilationTarget: Equatable, Sendable {
    case localOnly
    case tun(TUNGrant)
    case capture(CaptureMode)
}

public struct RuntimeConfiguration: Sendable, CustomStringConvertible {
    public var description: String { "RuntimeConfiguration(已隐藏)" }
    /// Groups explicitly changed by this operation, independent of reload vs restart.
    package let requestedGroups: Set<String>
    public let configuration: EffectiveConfiguration
    public let documents: [UUID: SourceDocument]
    public let library: PersonalLibrary
    public let settings: AppSettings
    public let target: CompilationTarget
    package let dynamicTUN: Bool
    /// Binds recovery to the network observed by the host, never emitted in YAML.
    package let networkRevision: UUID?
    /// Stable identity, resolved against this candidate's authorized outlets.
    package let dnsPrimary: String?
    /// Display metadata only. Never emitted into the core configuration.
    public let outletRegions: [String: ServerRegion]
    package let login: (id: UUID, value: ProxyLogin)?

    public init(configuration: EffectiveConfiguration, documents: [UUID: SourceDocument],
                library: PersonalLibrary, settings: AppSettings, target: CompilationTarget, login: (id: UUID, value: ProxyLogin)? = nil,
                outletRegions: [String: ServerRegion] = [:], networkRevision: UUID? = nil, dnsPrimary: String? = nil, dynamicTUN: Bool = false,
                requestedGroups: Set<String> = []) {
        self.requestedGroups = requestedGroups
        self.dynamicTUN = dynamicTUN
        self.configuration = configuration
        self.documents = documents
        self.library = library
        var settings = settings
        settings.proxy.credentialID = settings.proxy.lanCredentialID
        self.settings = settings
        self.target = target
        self.networkRevision = networkRevision
        self.dnsPrimary = dnsPrimary
        self.outletRegions = outletRegions
        self.login = settings.proxy.allowLan ? login : nil
    }

    package func matchesAuthentication(listeners: ProxySettings, login: ProxyLogin?) -> Bool {
        guard listeners.credentialID == self.settings.proxy.credentialID else { return false }
        guard let id = listeners.credentialID else { return true }
        guard let login, let replacement = self.login, replacement.id == id else { return false }
        // Swift string equality normalizes Unicode. SOCKS and HTTP compare bytes.
        return login.username.utf8.elementsEqual(replacement.value.username.utf8)
            && login.password.utf8.elementsEqual(replacement.value.password.utf8)
    }
}

/// Zero-based positions within an immutable candidate. Group ordinals refer
/// to definitions in the merged source, never the kernel's enumeration order.
public struct RuleLocation: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case rules, original, prepend, append, fallback, subRule, ruleProvider
        case personal(UUID), preference(SettingID)
    }

    public let kind: Kind
    public let source: UUID?
    public let version: UUID?
    public let revision: Int?
    public let group: Int?
    public let index: Int?
    public let protection: Bool

    package init(_ kind: Kind, source: UUID? = nil, version: UUID? = nil, revision: Int? = nil,
                 group: Int? = nil, index: Int? = nil, protection: Bool = false) {
        self.kind = kind
        self.source = source
        self.version = version
        self.revision = revision
        self.group = group
        self.index = index
        self.protection = protection
    }
}

/// Only fixed, safe messages are suitable for presentation. Locations stay separate.
public struct CompilationDiagnostic: LocalizedError, Equatable {
    public let code: String
    public let message: String
    public let resource: String?
    public let index: Int?
    public let location: RuleLocation?
    public var errorDescription: String? { message }

    private let section: String?

    /// Only fixed labels can enter the journal and exported report.
    public var logCode: StaticString {
        switch code {
        case "invalid_rule": return "invalid_rule"
        case "invalid_proxy": return "invalid_proxy"
        case "invalid_group": return "invalid_group"
        case "invalid_provider": return "invalid_provider"
        case "invalid_selection": return "invalid_selection"
        case "rule_provider": return "rule_provider"
        case "provider_content": return "provider_content"
        case "offline_unsupported":
            switch section {
            case "proxy-providers": return "offline_unsupported.proxy-providers"
            case "proxy-groups": return "offline_unsupported.proxy-groups"
            case "proxies": return "offline_unsupported.proxies"
            case "rule-providers": return "offline_unsupported.rule-providers"
            case "sub-rules": return "offline_unsupported.sub-rules"
            case "rules": return "offline_unsupported.rules"
            default: return "offline_unsupported"
            }
        default: return "compilation"
        }
    }

    package init(_ code: String, _ message: String, resource: String? = nil, index: Int? = nil,
                 location: RuleLocation? = nil, section: String? = nil) {
        self.section = section
        self.code = code
        self.message = message
        self.resource = resource
        self.location = location
        self.index = index
    }
}
