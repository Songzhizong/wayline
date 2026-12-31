import Foundation
import Security
import CryptoKit

public enum HelperIdentity {
    #if DEBUG
    public static let label = "local.wayline.helper.dev"
    public static let tunDirectory = "/private/var/run/local.wayline.tun.dev"
    public static let root = "/Library/WaylineDev"
    public static let name = "WaylineDevSvc"
    public static let clientID = "local.wayline.app.dev"
    public static let coreID = "local.wayline.core.dev"
    public static let app = Bundle.main.bundleURL.resolvingSymlinksInPath().path
    #else
    public static let label = "local.wayline.helper"
    public static let tunDirectory = "/private/var/run/local.wayline.tun.release"
    public static let root = "/Library/Wayline"
    public static let name = "WaylineHelper"
    public static let clientID = "local.wayline.app"
    public static let coreID = "local.wayline.core"
    public static let app = "/Applications/Wayline.app"
    #endif
    public static let mach = label + ".proxy"
    public static let version = 2
    public static let dnsVersion = 3
    // Never ask a legacy v4 daemon to start its external-FD worker.
    public static let coreVersion = 5
    public static let tunVersion = 6
    public static let updateCoreVersion = 7
    public static let executable = root + "/" + name
    public static let coreExecutable = root + "/WaylineCore"
    public static let plist = "/Library/LaunchDaemons/" + label + ".plist"

    // Derive the peer pin from our own signed image. The root image is installed
    // only after verifying both signatures against the selected local leaf.
    public static func requirement(client: Bool, core: Bool = false) throws -> String {
        try requirement(identifier: core ? coreID : client ? clientID : label)
    }

    public static func diskImageRequirement() throws -> String {
        try requirement(identifier: "local.wayline.image")
    }

    private static func requirement(identifier id: String) throws -> String {
        var code: SecCode?
        var image: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &image) == errSecSuccess, let image,
              SecCodeCopySigningInformation(image, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let chain = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let certificate = chain.first else { throw HelperFailure.identity }
        let fingerprint = Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02X", $0) }.joined()
        return "identifier \"\(id)\" and certificate leaf = H\"\(fingerprint)\""
    }
}

// Preserve the original Objective-C name used by existing XPC peers.
@objc(_TtP18WaylineSystemProxy21WaylineHelperProtocol_) public protocol WaylineHelperProtocol {
    func handshake(_ nonce: String, version: Int, reply: @escaping @Sendable (String, Int, Int32, String) -> Void)
    func start(_ session: String, plan: Data, reply: @escaping @Sendable (Int) -> Void)
    func verify(_ session: String, reply: @escaping @Sendable (Int) -> Void)
    func stop(_ session: String, reply: @escaping @Sendable (Int) -> Void)
    func dns(_ session: String, pid: Int32, port: Int, reply: @escaping @Sendable (Int) -> Void)
    func tun(_ session: String, operation: Int, reply: @escaping @Sendable (Int) -> Void)
    func launchCore(_ session: String, country: Data,
                    reply: @escaping @Sendable (Int, Int32, FileHandle?, FileHandle?, FileHandle?) -> Void)
    func stopCore(_ session: String, pid: Int32, reply: @escaping @Sendable (Int) -> Void)
    func updateCore(_ image: Data, reply: @escaping @Sendable (Int) -> Void)
    func health(reply: @escaping @Sendable (Int) -> Void)
    func drain(reply: @escaping @Sendable (Int) -> Void)
}

public enum TUNOperation: Int, Sendable { case start = 1, renew, stop }

public enum HelperFailure: Int, LocalizedError {
    case identity = 1, version, unavailable, timeout, installation, approval, conflict, busy, recovery, changed, invalid, expired, service
    case incomplete, publication, permissionUnknown, incompatibleProtocol, tunConflict, tunRecovery, waitingForNetwork
    case matchingProxy, unusedProxy, otherProxy
    case bypassChanged, ownershipLost, verificationFailed

    public var errorDescription: String? {
        switch self {
        case .waitingForNetwork: String(localized: "等待网络连接", table: "Runtime")
        case .tunConflict: String(localized: "无法开启 TUN。请确认没有其他 Wayline 实例、VPN 或可用的 IPv6 默认出口。", table: "Runtime")
        case .tunRecovery: String(localized: "TUN 恢复待核实。请在系统服务中重新检查，保留恢复记录。", table: "Runtime")
        case .permissionUnknown: String(localized: "暂时无法确认 \(HelperIdentity.name) 的后台权限。请检查「登录项与扩展」。", table: "Runtime")
        case .incomplete: String(localized: "服务文件不完整或属于其他安装。请核对安装来源，保留恢复记录。", table: "Runtime")
        case .publication: String(localized: "服务文件已安装，但系统未加载任务。请检查后台活动，允许后可点“启动服务”。", table: "Runtime")
        case .identity: String(localized: "无法核实特权服务身份，请检查安装包。", table: "Runtime")
        case .version: String(localized: "系统服务或内核版本不匹配。请停止代理，在「设置 → 高级 → 系统服务」中重新安装。", table: "Runtime")
        case .incompatibleProtocol: String(localized: "特权服务版本与应用不符。请用原版本恢复并移除服务，再安装新版。", table: "Runtime")
        case .unavailable: String(localized: "特权服务连接中断，系统代理状态待核实。请检查服务授权。", table: "Runtime")
        case .timeout: String(localized: "服务响应超时，系统代理状态待核实。请检查服务或执行应急恢复。", table: "Runtime")
        #if DEBUG
        case .installation: String(localized: "请在开发版的「设置 → 高级 → 系统服务」中安装并授权开发服务。", table: "Runtime")
        #else
        case .installation: String(localized: "请从“应用程序”打开已安装的 Wayline，在“设置 → 高级 → 系统服务”中注册并检查连接。", table: "Runtime")
        #endif
        case .approval: String(localized: "请在“登录项与扩展”中允许 \(HelperIdentity.name) 在后台运行。", table: "Runtime")
        case .matchingProxy: String(localized: "系统代理已指向 Wayline。重新接管后，停止接管时会关闭这些代理。", table: "Runtime")
        case .unusedProxy: String(localized: "系统代理指向空闲的本地端口。清理并接管后，停止接管时会关闭这些代理。", table: "Runtime")
        case .otherProxy: String(localized: "系统代理指向其他已占用的本地端口。临时切换后，停止接管时会恢复原代理。", table: "Runtime")
        case .conflict: String(localized: "网络服务已有代理或自动配置，请检查系统网络设置。", table: "Runtime")
        case .busy: String(localized: "已有其他会话或正在维护，请稍后再试。", table: "Runtime")
        case .recovery: String(localized: "可能残留系统代理，请检查网络设置并执行应急恢复。", table: "Runtime")
        case .bypassChanged: String(localized: "系统代理绕过规则已被修改。已保留外部规则，请核对后手动开启系统代理。", table: "Runtime")
        case .ownershipLost: String(localized: "无法确认监听归属，系统代理已停止。请检查本地监听后重新开启。", table: "Runtime")
        case .changed: String(localized: "网络或代理设置发生变化，已保留外部修改，请核对系统设置。", table: "Runtime")
        case .invalid: String(localized: "接管参数无效，请检查端口及目标网络服务。", table: "Runtime")
        case .expired: String(localized: "接管会话已结束，请重新确认网络状态。", table: "Runtime")
        case .verificationFailed: String(localized: "系统代理核验失败，已停止接管。请检查网络设置后重新开启。", table: "Runtime")
        case .service: String(localized: "无法管理特权服务，请检查安装位置、签名和系统批准状态。", table: "Runtime")
        }
    }
}
