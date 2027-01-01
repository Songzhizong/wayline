import Foundation

public enum CredentialFailure: LocalizedError, Equatable, Sendable {
    case missing, unavailable, corrupt

    public var errorDescription: String? {
        switch self {
        case .missing: String(localized: "未找到局域网认证凭据，请重新设置认证或恢复含认证的备份。", table: "Settings")
        case .unavailable: String(localized: "无法验证代理凭据，请检查凭据文件权限后重试。", table: "Settings")
        case .corrupt: String(localized: "代理凭据损坏，请重新设置认证或恢复含认证的备份。", table: "Settings")
        }
    }
}

public enum CredentialStatus: Equatable, Sendable {
    case disabled, unchecked, valid, failed(CredentialFailure)

    public var title: String {
        switch self {
        case .disabled: String(localized: "未启用")
        case .unchecked: String(localized: "待验证", table: "Settings")
        case .valid: String(localized: "已启用")
        case .failed(.missing): String(localized: "未找到凭据", table: "Settings")
        case .failed(.unavailable): String(localized: "无法验证", table: "Settings")
        case .failed(.corrupt): String(localized: "凭据损坏", table: "Settings")
        }
    }

    public var problem: String? {
        switch self {
        case .failed(let failure): failure.errorDescription
        case .unchecked: String(localized: "代理凭据尚未验证，请重试。", table: "Settings")
        default: nil
        }
    }
}
