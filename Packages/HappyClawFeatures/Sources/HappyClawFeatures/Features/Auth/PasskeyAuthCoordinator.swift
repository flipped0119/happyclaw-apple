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
            return "域名 \(host) 尚未与本应用配置 Apple 关联域名（Associated Domains），请改用「扫码配对」或「账号密码」登录。"
        case let .authorizationFailed(detail):
            return "通行密钥认证失败：\(detail)"
        }
    }
}

/// Manages a single in-flight async authentication continuation with strict request-token
/// identity matching so:
/// 1. Starting a new request cancels the previous active session/controller and resumes its
///    continuation with `PasskeyAuthError.cancelled`.
/// 2. Late or duplicate callbacks from an older/cancelled request are discarded and can never
///    resume the active request's continuation or trigger `SWIFT TASK CONTINUATION MISUSE`.
@MainActor
final class SingleFlightAuthGate<Value: Sendable> {
    private var activeToken: UUID?
    private var continuation: CheckedContinuation<Value, any Error>?
    private var cancelActive: (() -> Void)?

    func begin(
        start: (UUID) -> (() -> Void)?
    ) async throws -> Value {
        cancelCurrent()
        let token = UUID()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled {
                    cont.resume(throwing: PasskeyAuthError.cancelled)
                    return
                }
                self.activeToken = token
                self.continuation = cont
                let cancelHandler = start(token)
                if self.activeToken == token {
                    if let cancelHandler {
                        self.cancelActive = cancelHandler
                    } else {
                        self.finish(token: token, result: .failure(PasskeyAuthError.cancelled))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(token: token)
            }
        }
    }

    func cancel(token: UUID) {
        guard activeToken == token else { return }
        cancelCurrent()
    }

    @discardableResult
    func finish(token: UUID, result: Result<Value, any Error>) -> Bool {
        guard activeToken == token, let cont = continuation else {
            return false
        }
        activeToken = nil
        continuation = nil
        cancelActive = nil
        cont.resume(with: result)
        return true
    }

    func cancelCurrent() {
        let pendingCancel = cancelActive
        let pendingCont = continuation
        activeToken = nil
        continuation = nil
        cancelActive = nil
        pendingCancel?()
        pendingCont?.resume(throwing: PasskeyAuthError.cancelled)
    }
}

/// Coordinates native Passkey authentication (`ASAuthorizationPlatformPublicKeyCredentialProvider`)
/// when the server domain declares Apple Associated Domains (`webcredentials:<host>`).
/// Self-hosted servers without compile-time Associated Domains use QR pairing (`HCPairingLink`).
@MainActor
public final class PasskeyAuthCoordinator: NSObject {
    private let passkeyGate = SingleFlightAuthGate<PasskeyAssertionPayload>()
    private var activeController: ASAuthorizationController?
    private var activePasskeyToken: UUID?
    private var activeHost: String = ""
    private var nativePasskeyOverride: (@MainActor (PasskeyLoginOptions, URL) async throws -> PasskeyAssertionPayload)?

    public override init() {
        super.init()
    }

    init(
        nativePasskeyOverride: @escaping @MainActor (PasskeyLoginOptions, URL) async throws -> PasskeyAssertionPayload
    ) {
        self.nativePasskeyOverride = nativePasskeyOverride
        super.init()
    }

    public func assertPasskey(options: PasskeyLoginOptions, serverURL: URL) async throws -> PasskeyAssertionPayload {
        if let nativePasskeyOverride {
            return try await nativePasskeyOverride(options, serverURL)
        }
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

        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
        let request = provider.createCredentialAssertionRequest(challenge: challengeData)
        if let allowList = options.allowCredentials, !allowList.isEmpty {
            request.allowedCredentials = allowList.compactMap { item in
                guard let idData = Base64URLCodec.decode(item.id) else { return nil }
                return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: idData)
            }
        }

        return try await passkeyGate.begin { [weak self] token in
            guard let self else { return nil }
            self.activeHost = rpId
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.activeController = controller
            self.activePasskeyToken = token
            controller.performRequests()
            return { [weak self, weak controller] in
                controller?.cancel()
                guard let self, self.activePasskeyToken == token else { return }
                self.activeController = nil
                self.activePasskeyToken = nil
            }
        }
        #else
        throw PasskeyAuthError.unsupportedPlatform
        #endif
    }

    public func cancelActiveRequests() {
        passkeyGate.cancelCurrent()
    }

    static func resolvePresentationAnchor() -> ASPresentationAnchor {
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
        guard controller === activeController, let token = activePasskeyToken else {
            return
        }
        activeController = nil
        activePasskeyToken = nil

        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            passkeyGate.finish(token: token, result: .failure(PasskeyAuthError.authorizationFailed("未收到平台通行密钥凭据")))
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
        passkeyGate.finish(token: token, result: .success(payload))
    }

    public func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: any Error
    ) {
        guard controller === activeController, let token = activePasskeyToken else {
            return
        }
        let host = activeHost
        activeController = nil
        activePasskeyToken = nil

        let nsError = error as NSError
        if nsError.domain == ASAuthorizationError.errorDomain {
            switch nsError.code {
            case ASAuthorizationError.canceled.rawValue:
                passkeyGate.finish(token: token, result: .failure(PasskeyAuthError.cancelled))
                return
            case ASAuthorizationError.notHandled.rawValue,
                 ASAuthorizationError.failed.rawValue,
                 ASAuthorizationError.unknown.rawValue:
                let msg = nsError.localizedDescription
                if msg.localizedCaseInsensitiveContains("associated")
                    || msg.localizedCaseInsensitiveContains("domain")
                    || msg.localizedCaseInsensitiveContains("entitlement")
                    || msg.localizedCaseInsensitiveContains("relying party") {
                    passkeyGate.finish(token: token, result: .failure(PasskeyAuthError.domainNotAssociated(host: host)))
                    return
                }
                passkeyGate.finish(token: token, result: .failure(PasskeyAuthError.authorizationFailed(msg)))
                return
            default:
                break
            }
        }
        passkeyGate.finish(token: token, result: .failure(PasskeyAuthError.authorizationFailed(error.localizedDescription)))
    }
}
#endif
