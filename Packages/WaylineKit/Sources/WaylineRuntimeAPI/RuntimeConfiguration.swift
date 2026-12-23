import Foundation
import WaylineApplication
import WaylineDomain

public enum CompilationTarget: Equatable, Sendable {
    case localOnly
    case capture(CaptureMode)
}

public struct RuntimeConfiguration: Sendable, CustomStringConvertible {
    public var description: String { "RuntimeConfiguration(已隐藏)" }
    public let configuration: EffectiveConfiguration
    public let documents: [UUID: SourceDocument]
    public let library: PersonalLibrary
    public let settings: AppSettings
    public let target: CompilationTarget
    /// Display metadata only. Never emitted into the core configuration.
    public let outletRegions: [String: ServerRegion]
    package let login: (id: UUID, value: ProxyLogin)?

    public init(configuration: EffectiveConfiguration, documents: [UUID: SourceDocument],
                library: PersonalLibrary, settings: AppSettings, target: CompilationTarget, login: (id: UUID, value: ProxyLogin)? = nil,
                outletRegions: [String: ServerRegion] = [:]) {
        self.configuration = configuration
        self.documents = documents
        self.library = library
        self.settings = settings
        self.target = target
        self.outletRegions = outletRegions
        self.login = login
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

/// Only fixed, safe messages are suitable for presentation. Locations stay separate.
public struct CompilationDiagnostic: LocalizedError, Equatable {
    public let code: String
    public let message: String
    public let resource: String?
    public let index: Int?
    public var errorDescription: String? { message }

    package init(_ code: String, _ message: String, resource: String? = nil, index: Int? = nil) {
        self.code = code
        self.message = message
        self.resource = resource
        self.index = index
    }
}
