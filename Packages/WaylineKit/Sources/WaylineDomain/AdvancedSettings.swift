import Foundation

public struct AdvancedSettings: Codable, Equatable, Sendable {
    public enum Level: String, Codable, CaseIterable, Sendable {
        case debug, info, warning, error, silent
    }
    public var appLevel = Level.info
    public var kernelLevel = Level.info
    public var saveToDisk = false
    // Older settings enabled application events only.
    private var includeKernelLogs: Bool?
    public var saveKernelLogs: Bool {
        get { includeKernelLogs == true }
        set { includeKernelLogs = newValue ? true : nil }
    }
    public var retentionDays = 7
    public var maxSizeMB = 100
    public var recordConnections = false
    public var autoCleanup = true
    public init() {}

    public var isValid: Bool {
        (1...365).contains(retentionDays) && (1...2048).contains(maxSizeMB)
    }
}

extension AppSettings {
    public func validatedImport() throws -> Self {
        var copy = self
        copy.migrateCapture()
        guard schemaVersion == 1 else { throw CocoaError(.fileReadCorruptFile) }
        if let issue = copy.parameterIssues().first { throw issue }
        copy.proxy.credentialID = nil
        copy.appearance.normalize()
        copy.bypass.bypassList = try BypassSettings.parse(bypass.bypassList.joined(separator: "\n"))
        copy.tun = try tun.validated(mtuText: String(tun.mtu), included: tun.routeAddress.joined(separator: "\n"),
                                     excluded: tun.routeExcludeAddress.joined(separator: "\n"))
        copy.kernel = try kernel.validated(force: kernel.sniffer.forceDomains.joined(separator: "\n"),
                                           skip: kernel.sniffer.skipDomains.joined(separator: "\n"))
        return copy
    }
}
