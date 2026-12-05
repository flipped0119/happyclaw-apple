import AuthenticationServices
import Foundation
import HappyClawKit

#if os(iOS)
import UIKit
#endif

public enum PasskeyAuthError: LocalizedError, Sendable {
    case unsupportedPlatform
    case invalidChallenge
    case invalidRelyingParty
    case cancelled
    case domainNotAssociated(host: String)
    case authorizationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "当前平台不支持原生通行密钥认证。"
        case .invalidChallenge:
            return "服务端返回的通行密钥 challenge 无效。"
        case .invalidRelyingParty:
            return "通行密钥需要 HTTPS 域名（不能使用 IP 地址）。"
        case .cancelled:
            return "已取消通行密钥登录。"
        case let .domainNotAssociated(host):
            return "域名 \(host) 尚未配置 Apple 关联域名（/.well-known/apple-app-site-association），暂无法唤起原生通行密钥；请先使用密码登录或完成域名关联配置。"
        case let .authorizationFailed(detail):
            return "通行密钥认证失败：\(detail)"
        }
    }
}

/// Coordinates native Face ID / Touch ID Passkey assertions via `AuthenticationServices`
/// against HappyClaw's `/api/auth/passkey/login/options` and `/api/auth/passkey/login` endpoints.
@MainActor
public final class PasskeyAuthCoordinator: NSObject {
    private var continuation: CheckedContinuation<PasskeyAssertionPayload, any Error>?
    private var activeController: ASAuthorizationController?
    private var activeHost: String = ""

    public func assertPasskey(options: PasskeyLoginOptions, serverURL: URL) async throws -> PasskeyAssertionPayload {
        #if os(iOS)
        guard let challengeData = Base64URLCodec.decode(options.challenge), !challengeData.isEmpty else {
            throw PasskeyAuthError.invalidChallenge
        }
        let rpId = (options.rpId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? serverURL.host
            ?? ""
        guard !rpId.isEmpty else {
            throw PasskeyAuthError.invalidRelyingParty
        }

        activeHost = rpId
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
        let request = provider.createCredentialAssertionRequest(challenge: challengeData)
        if let allowList = options.allowCredentials, !allowList.isEmpty {
            request.allowedCredentials = allowList.compactMap { item in
                guard let idData = Base64URLCodec.decode(item.id) else { return nil }
                return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: idData)
            }
        }

        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.activeController = controller
            controller.performRequests()
        }
        #else
        throw PasskeyAuthError.unsupportedPlatform
        #endif
    }
}

#if os(iOS)
extension PasskeyAuthCoordinator: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        if let firstScene = scenes.first {
            return ASPresentationAnchor(windowScene: firstScene)
        }
        return ASPresentationAnchor()
    }

    public func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        defer {
            activeController = nil
            continuation = nil
        }
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            continuation?.resume(throwing: PasskeyAuthError.authorizationFailed("未收到平台通行密钥凭据"))
            return
        }
        let credentialId = Base64URLCodec.encode(credential.credentialID)
        let payload = PasskeyAssertionPayload(
            id: credentialId,
            rawId: credentialId,
            type: "public-key",
            response: .init(
                clientDataJSON: Base64URLCodec.encode(credential.rawClientDataJSON),
                authenticatorData: Base64URLCodec.encode(credential.rawAuthenticatorData),
                signature: Base64URLCodec.encode(credential.signature),
                userHandle: credential.userID.flatMap { $0.isEmpty ? nil : Base64URLCodec.encode($0) }
            )
        )
        continuation?.resume(returning: payload)
    }

    public func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: any Error
    ) {
        defer {
            activeController = nil
            continuation = nil
        }
        let nsError = error as NSError
        if nsError.domain == ASAuthorizationError.errorDomain,
           let code = ASAuthorizationError.Code(rawValue: nsError.code) {
            switch code {
            case .canceled:
                continuation?.resume(throwing: PasskeyAuthError.cancelled)
                return
            case .notInteractive, .failed, .invalidResponse:
                if nsError.localizedDescription.localizedCaseInsensitiveContains("associated")
                    || nsError.localizedDescription.localizedCaseInsensitiveContains("domain") {
                    continuation?.resume(throwing: PasskeyAuthError.domainNotAssociated(host: activeHost))
                    return
                }
            default:
                break
            }
        }
        continuation?.resume(throwing: PasskeyAuthError.authorizationFailed(error.localizedDescription))
    }
}
#endif
