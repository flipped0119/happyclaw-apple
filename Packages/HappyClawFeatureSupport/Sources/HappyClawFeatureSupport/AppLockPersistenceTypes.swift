import Foundation
import HappyClawCore
import HappyClawKit

public enum AppLockPersistenceIssue: Equatable, Sendable {
    case primaryLockStateWriteFailed(String)
    case sharedMirrorLockStateWriteFailed(String)
    case primaryCredentialProtectionFailed(String)
    case extensionCredentialSyncFailed(String)

    public var userMessage: String {
        switch self {
        case .primaryLockStateWriteFailed: "本机应用锁设置保存失败"
        case .sharedMirrorLockStateWriteFailed: "扩展应用锁设置同步失败"
        case .primaryCredentialProtectionFailed: "本机登录凭据保护更新失败"
        case .extensionCredentialSyncFailed: "扩展登录凭据同步失败"
        }
    }

    init(_ storeIssue: AppLockStorePersistenceIssue) {
        switch storeIssue {
        case .primaryWriteFailed(let message): self = .primaryLockStateWriteFailed(message)
        case .sharedMirrorWriteFailed(let message): self = .sharedMirrorLockStateWriteFailed(message)
        }
    }

    var isSameDestinationCategory: Int {
        switch self {
        case .primaryLockStateWriteFailed: 0
        case .sharedMirrorLockStateWriteFailed: 1
        case .primaryCredentialProtectionFailed: 2
        case .extensionCredentialSyncFailed: 3
        }
    }
}

public enum AppLockMutationFailureReason: Equatable, Sendable {
    case busy, authenticationFailed
    case authenticationUnavailable(String)
    case persistenceFailed([AppLockPersistenceIssue])
}

public enum AppLockMutationResult: Equatable, Sendable {
    case persisted
    case partiallyPersisted(issues: [AppLockPersistenceIssue])
    case failed(reason: AppLockMutationFailureReason)

    public var isPersisted: Bool { self == .persisted }
    public var isPartiallyPersisted: Bool {
        if case .partiallyPersisted = self { return true }
        return false
    }
    public var issues: [AppLockPersistenceIssue] {
        switch self {
        case .partiallyPersisted(let issues), .failed(.persistenceFailed(let issues)): issues
        default: []
        }
    }
    public var userMessage: String? {
        switch self {
        case .persisted: nil
        case .failed(.busy): "正在验证身份，请稍后重试"
        case .failed(.authenticationFailed): "验证未通过，请重试"
        case .failed(.authenticationUnavailable(let reason)): reason
        default: issues.map(\.userMessage).joined(separator: "、") + "，请重试"
        }
    }
}

public struct AppLockStateTransition: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case enable, disable, changeDelay, lock, unlock, reconcile }
    public let kind: Kind
    public let targetEnabled: Bool
    public let targetDelay: AppLockCoordinator.LockDelay
    public let targetLocked: Bool
    public let authenticationContext: HCAuthContextBox?

    public init(kind: Kind, targetEnabled: Bool, targetDelay: AppLockCoordinator.LockDelay,
                targetLocked: Bool, authenticationContext: HCAuthContextBox?) {
        self.kind = kind
        self.targetEnabled = targetEnabled
        self.targetDelay = targetDelay
        self.targetLocked = targetLocked
        self.authenticationContext = authenticationContext
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.targetEnabled == rhs.targetEnabled && lhs.targetDelay == rhs.targetDelay
            && lhs.targetLocked == rhs.targetLocked && lhs.authenticationContext === rhs.authenticationContext
    }
}

extension AppLockStoreSaveResult {
    var persistenceIssues: [AppLockPersistenceIssue] {
        switch self {
        case .persisted: return []
        case .partiallyPersisted(let errors), .failed(let errors):
            return errors.map(AppLockPersistenceIssue.init)
        }
    }
}
