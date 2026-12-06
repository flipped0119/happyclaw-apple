import AuthenticationServices
import Foundation
import HappyClawKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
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
            return "域名 \(host) 尚未配置 Apple 关联域名，已尝试切换系统浏览器通行密钥通道。"
        case let .authorizationFailed(detail):
            return "通行密钥认证失败：\(detail)"
        }
    }
}

/// Coordinates Passkey authentication across iOS, iPadOS, and macOS:
/// 1. Native `ASAuthorizationPlatformPublicKeyCredentialProvider` when the server domain
///    declares Apple Associated Domains (`webcredentials:<host>`).
/// 2. Zero-config `ASWebAuthenticationSession` fallback (`GET /api/auth/passkey/apple-bridge`)
///    that invokes Safari's built-in Face ID / Touch ID WebAuthn for ANY self-hosted HTTPS
///    domain without AASA setup and returns a single-use `happyclaw://pair` callback.
@MainActor
public final class PasskeyAuthCoordinator: NSObject {
    private var continuation: CheckedContinuation<PasskeyAssertionPayload, any Error>?
    private var webContinuation: CheckedContinuation<HCPairingLink, any Error>?
    private var activeController: ASAuthorizationController?
    private var activeWebAuthSession: ASWebAuthenticationSession?
    private var activeHost: String = ""

    public func cancel() {
        activeController?.cancel()
        activeController = nil
        activeWebAuthSession?.cancel()
        activeWebAuthSession = nil
        continuation?.resume(throwing: PasskeyAuthError.cancelled)
        continuation = nil
        webContinuation?.resume(throwing: PasskeyAuthError.cancelled)
        webContinuation = nil
    }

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

    /// Universal self-hosted Passkey login via Apple's system `ASWebAuthenticationSession`.
    /// Works on ANY HTTPS domain without requiring compile-time `webcredentials:` AASA entitlements.
    public func authenticateViaWebSession(serverURL: URL) async throws -> HCPairingLink {
        guard var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else {
            throw PasskeyAuthError.invalidRelyingParty
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + "/api/auth/passkey/apple-bridge"
        guard let bridgeURL = components.url else {
            throw PasskeyAuthError.invalidRelyingParty
        }

        return try await withCheckedThrowingContinuation { cont in
            self.webContinuation = cont
            let session = ASWebAuthenticationSession(
                url: bridgeURL,
                callbackURLScheme: "happyclaw"
            ) { [weak self] callbackURL, error in
                Task { @MainActor [weak self] in
                    guard let cont = self?.webContinuation else { return }
                    self?.webContinuation = nil
                    self?.activeWebAuthSession = nil
                    if let error {
                        let nsErr = error as NSError
                        if nsErr.domain == ASWebAuthenticationSessionErrorDomain,
                           nsErr.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            cont.resume(throwing: PasskeyAuthError.cancelled)
                        } else {
                            cont.resume(throwing: PasskeyAuthError.authorizationFailed(error.localizedDescription))
                        }
                        return
                    }
                    guard let callbackURL, let link = HCPairingLink.parse(callbackURL) else {
                        cont.resume(throwing: PasskeyAuthError.authorizationFailed("未收到有效的通行密钥配对回调"))
                        return
                    }
                    cont.resume(returning: link)
                }
            }
            session.presentationContextProvider = self
            // Keep default (non-ephemeral) so Safari's saved Passkeys & iCloud Keychain credentials are available.
            session.prefersEphemeralWebBrowserSession = false
            self.activeWebAuthSession = session
            if !session.start() {
                self.webContinuation = nil
                self.activeWebAuthSession = nil
                cont.resume(throwing: PasskeyAuthError.authorizationFailed("无法启动系统通行密钥认证窗口"))
            }
        }
    }
}

extension PasskeyAuthCoordinator: ASWebAuthenticationPresentationContextProviding {
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        Self.resolvePresentationAnchor()
    }

    private static func resolvePresentationAnchor() -> ASPresentationAnchor {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        if let firstScene = scenes.first {
            return ASPresentationAnchor(windowScene: firstScene)
        }
        return ASPresentationAnchor()
        #elseif os(macOS)
        return NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
        #else
        return ASPresentationAnchor()
        #endif
    }
}

#if os(iOS)
extension PasskeyAuthCoordinator: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        Self.resolvePresentationAnchor()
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
        if nsError.domain == ASAuthorizationError.errorDomain {
            switch nsError.code {
            case ASAuthorizationError.canceled.rawValue:
                continuation?.resume(throwing: PasskeyAuthError.cancelled)
                return
            case ASAuthorizationError.notHandled.rawValue,
                 ASAuthorizationError.failed.rawValue,
                 ASAuthorizationError.unknown.rawValue:
                let msg = nsError.localizedDescription
                if msg.localizedCaseInsensitiveContains("associated")
                    || msg.localizedCaseInsensitiveContains("domain")
                    || msg.localizedCaseInsensitiveContains("entitlement")
                    || msg.localizedCaseInsensitiveContains("relying party") {
                    continuation?.resume(throwing: PasskeyAuthError.domainNotAssociated(host: activeHost))
                    return
                }
                continuation?.resume(throwing: PasskeyAuthError.authorizationFailed(msg))
                return
            default:
                break
            }
        }
        continuation?.resume(throwing: PasskeyAuthError.authorizationFailed(error.localizedDescription))
    }
}
#endif
