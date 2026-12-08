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

/// Minimal abstraction over `ASWebAuthenticationSession` so concurrent/late-callback
/// state machine transitions can be unit-tested deterministically without UI windows.
@MainActor
protocol WebAuthSessionControlling: AnyObject {
    @discardableResult
    func start() -> Bool
    func cancel()
}

@MainActor
private final class SystemWebAuthSessionHandle: WebAuthSessionControlling {
    private let session: ASWebAuthenticationSession

    init(
        url: URL,
        callbackURLScheme: String,
        presentationContextProvider: any ASWebAuthenticationPresentationContextProviding,
        completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
    ) {
        let session = ASWebAuthenticationSession(
            url: url,
            callbackURLScheme: callbackURLScheme,
            completionHandler: completionHandler
        )
        session.presentationContextProvider = presentationContextProvider
        // Keep default (non-ephemeral) so Safari's saved Passkeys & iCloud Keychain credentials are available.
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
    }

    func start() -> Bool {
        session.start()
    }

    func cancel() {
        session.cancel()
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
    typealias WebAuthSessionFactory = @MainActor (
        URL,
        String,
        @escaping @Sendable (URL?, (any Error)?) -> Void
    ) -> any WebAuthSessionControlling

    private let passkeyGate = SingleFlightAuthGate<PasskeyAssertionPayload>()
    private let webAuthGate = SingleFlightAuthGate<HCPairingLink>()
    private var activeController: ASAuthorizationController?
    private var activePasskeyToken: UUID?
    private var activeWebAuthSession: (any WebAuthSessionControlling)?
    private var activeHost: String = ""
    private var webAuthSessionFactory: WebAuthSessionFactory?
    private var nativePasskeyOverride: (@MainActor (PasskeyLoginOptions, URL) async throws -> PasskeyAssertionPayload)?
    private var webSessionOverride: (@MainActor (URL) async throws -> HCPairingLink)?

    public override init() {
        super.init()
    }

    init(webAuthSessionFactory: @escaping WebAuthSessionFactory) {
        self.webAuthSessionFactory = webAuthSessionFactory
        super.init()
    }

    init(
        nativePasskeyOverride: @escaping @MainActor (PasskeyLoginOptions, URL) async throws -> PasskeyAssertionPayload,
        webAuthSessionFactory: WebAuthSessionFactory? = nil,
        webSessionOverride: (@MainActor (URL) async throws -> HCPairingLink)? = nil
    ) {
        self.nativePasskeyOverride = nativePasskeyOverride
        self.webAuthSessionFactory = webAuthSessionFactory
        self.webSessionOverride = webSessionOverride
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

    /// Universal self-hosted Passkey login via Apple's system `ASWebAuthenticationSession`.
    /// Works on ANY HTTPS domain without requiring compile-time `webcredentials:` AASA entitlements.
    public func authenticateViaWebSession(serverURL: URL) async throws -> HCPairingLink {
        if let webSessionOverride {
            return try await webSessionOverride(serverURL)
        }
        guard let scheme = serverURL.scheme?.lowercased(),
              scheme == "https",
              let host = serverURL.host,
              !host.isEmpty,
              var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else {
            throw PasskeyAuthError.invalidRelyingParty
        }
        let basePath = Self.normalizedBasePath(components.path)
        components.path = basePath + "/api/auth/passkey/apple-bridge"
        guard let bridgeURL = components.url else {
            throw PasskeyAuthError.invalidRelyingParty
        }

        return try await webAuthGate.begin { [weak self] token in
            guard let self else { return nil }
            let completion: @Sendable (URL?, (any Error)?) -> Void = { [weak self] callbackURL, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let result = Self.mapWebAuthCallback(
                        callbackURL: callbackURL,
                        error: error,
                        expectedServerURL: serverURL
                    )
                    if self.webAuthGate.finish(token: token, result: result) {
                        self.activeWebAuthSession = nil
                    }
                }
            }
            let session: any WebAuthSessionControlling
            if let factory = self.webAuthSessionFactory {
                session = factory(bridgeURL, "happyclaw", completion)
            } else {
                session = SystemWebAuthSessionHandle(
                    url: bridgeURL,
                    callbackURLScheme: "happyclaw",
                    presentationContextProvider: self,
                    completionHandler: completion
                )
            }
            self.activeWebAuthSession = session
            if !session.start() {
                if self.webAuthGate.finish(
                    token: token,
                    result: .failure(PasskeyAuthError.authorizationFailed("无法启动系统通行密钥认证窗口"))
                ) {
                    self.activeWebAuthSession = nil
                }
                return nil
            }
            return { [weak self, weak session] in
                session?.cancel()
                if let self, let current = self.activeWebAuthSession, current === session {
                    self.activeWebAuthSession = nil
                }
            }
        }
    }

    public func cancelActiveRequests() {
        passkeyGate.cancelCurrent()
        webAuthGate.cancelCurrent()
    }

    static func normalizedBasePath(_ rawPath: String) -> String {
        var path = rawPath
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    static func matchesExpectedBridgeServer(_ actual: URL, expected: URL) -> Bool {
        guard let actualComponents = URLComponents(url: actual, resolvingAgainstBaseURL: false),
              let expectedComponents = URLComponents(url: expected, resolvingAgainstBaseURL: false) else {
            return false
        }
        guard let actualScheme = actualComponents.scheme?.lowercased(),
              actualScheme == "https",
              let expectedScheme = expectedComponents.scheme?.lowercased(),
              actualScheme == expectedScheme else {
            return false
        }
        guard let actualHost = actualComponents.host?.lowercased(),
              !actualHost.isEmpty,
              let expectedHost = expectedComponents.host?.lowercased(),
              actualHost == expectedHost else {
            return false
        }
        guard actualComponents.user == nil, actualComponents.password == nil else {
            return false
        }
        let actualPort = actualComponents.port ?? 443
        let expectedPort = expectedComponents.port ?? 443
        guard actualPort == expectedPort else {
            return false
        }
        let actualPath = normalizedBasePath(actualComponents.path)
        let expectedPath = normalizedBasePath(expectedComponents.path)
        guard actualPath == expectedPath else {
            return false
        }
        guard actualComponents.query == nil, actualComponents.fragment == nil else {
            return false
        }
        return true
    }

    static func mapWebAuthCallback(
        callbackURL: URL?,
        error: (any Error)?,
        expectedServerURL: URL
    ) -> Result<HCPairingLink, any Error> {
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == ASWebAuthenticationSessionErrorDomain,
               nsErr.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                return .failure(PasskeyAuthError.cancelled)
            }
            return .failure(PasskeyAuthError.authorizationFailed(error.localizedDescription))
        }
        guard let callbackURL, let link = HCPairingLink.parse(callbackURL) else {
            return .failure(PasskeyAuthError.authorizationFailed("未收到有效的通行密钥配对回调"))
        }
        guard matchesExpectedBridgeServer(link.serverURL, expected: expectedServerURL) else {
            return .failure(PasskeyAuthError.authorizationFailed("通行密钥回调的服务器来源与当前目标地址不匹配"))
        }
        return .success(link)
    }
}

extension PasskeyAuthCoordinator: ASWebAuthenticationPresentationContextProviding {
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        Self.resolvePresentationAnchor()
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
