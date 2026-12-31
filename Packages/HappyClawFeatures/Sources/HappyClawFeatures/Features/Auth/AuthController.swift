import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// Login, passkey and QR-pairing flows (RFC-0001 M8, #98). The flows run against one
/// account-scoped `AppStore`; it keeps only thin forwarders so these steps no longer live in it.
@MainActor
struct AuthController {
    let store: AppStore

    func signInWithPasskey(serverURL rawURL: String, coordinator: PasskeyAuthCoordinator) async {
        store.authError = nil
        let normalized = store.normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "https", let host = url.host, !host.isEmpty else {
            store.authError = PasskeyAuthError.invalidRelyingParty.errorDescription
            return
        }

        guard !store.isSwitchingServer else { return }
        let scope = store.taskScope
        let attempt = UUID()
        store.serverSwitchAttempt = attempt
        let previousState = store.connectionState
        store.isSwitchingServer = true
        store.isAuthenticatingPasskey = true
        if case .signedOut = previousState { store.serverURLString = normalized; store.connectionState = .authenticating }
        defer {
            if store.serverSwitchAttempt == attempt {
                store.isAuthenticatingPasskey = false
                store.isSwitchingServer = false
            }
        }
        let client = store.makeAPIClient(baseURL: url)
        store.passkeyCoordinator = coordinator
        defer { if !scope.isClosed, store.serverSwitchAttempt == attempt { store.passkeyCoordinator = nil } }

        do {
            let options = try await client.passkeyLoginOptions()
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            let assertion = try await coordinator.assertPasskey(options: options, serverURL: url)
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            let (user, token) = try await client.verifyPasskeyLogin(assertion: assertion)
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            try await store.completeAuthentication(client: client, url: url, user: user, token: token)
        } catch PasskeyAuthError.cancelled {
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            store.connectionState = previousState
        } catch let error as PasskeyAuthError {
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            store.connectionState = previousState
            switch error {
            case .domainNotAssociated:
                store.authError = error.errorDescription
            case .unsupportedPlatform:
                store.authError = "当前平台不支持应用内通行密钥，请改用「扫码配对」或「账号密码」登录。"
            default:
                store.authError = error.localizedDescription
                store.showToast("通行密钥登录失败：\(error.localizedDescription)")
            }
        } catch {
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            store.connectionState = previousState
            store.authError = error.localizedDescription
            store.showToast("通行密钥登录失败：\(error.localizedDescription)")
        }
    }

    func presentPairingLink(_ link: HCPairingLink, appLock: AppLockCoordinator? = nil) {
        let lock = appLock ?? .shared
        if lock.effectiveIsLocked {
            store.pendingPairConfirmation = nil
            store.storePendingLockedPairingLink(link, appLock: lock)
            return
        }
        var knownURLs = store.sharedData.preferences.savedServerBookmarks.map(\.serverURL)
        if !store.serverURLString.isEmpty {
            knownURLs.append(store.serverURLString)
        }
        var currentAccount: String?
        if case .connected = store.connectionState, let user = store.currentUser {
            currentAccount = "\(user.username) @ \(ServerURLPolicy.evaluate(store.serverURLString)?.host ?? store.serverURLString)"
        }
        store.pendingPairConfirmation = HCPairConfirmation(
            link: link,
            existingServerURLs: knownURLs,
            currentAccount: currentAccount
        )
    }

    /// Redeem a user-confirmed one-time QR pairing code for a signed Bearer session.
    func redeemPairingLink(_ link: HCPairingLink) async {
        store.pendingPairConfirmation = nil
        store.authError = nil
        guard let evaluation = store.resolveAllowedServerURL(link.serverURL.absoluteString, toastPrefix: "配对失败") else {
            return
        }

        guard !store.isSwitchingServer else { return }
        let scope = store.taskScope
        let attempt = UUID()
        store.serverSwitchAttempt = attempt
        store.isSwitchingServer = true
        let previousState = store.connectionState
        if case .signedOut = store.connectionState { store.connectionState = .authenticating }
        defer { if store.serverSwitchAttempt == attempt { store.isSwitchingServer = false } }

        await redeemPairingLinkWithinAttempt(
            link,
            url: evaluation.url,
            attempt: attempt,
            scope: scope,
            previousState: previousState
        )
    }

    func redeemPairingLinkWithinAttempt(
        _ link: HCPairingLink,
        url: URL,
        attempt: UUID,
        scope: AccountTaskScope,
        previousState: AppStore.ConnectionState
    ) async {
        let client = store.makeAPIClient(baseURL: url)

        do {
            let (user, token) = try await client.redeemPairingCode(code: link.code, deviceName: AppStore.pairingDeviceName)
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            // The pairing code was accepted, so the account is switching: routes queued for the old
            // account must not run against the new one (RFC-0001 R0-5.10). A rejected code or a
            // failed request keeps them; once the code is accepted they are dropped even if the
            // following session validation fails, which errs on the side of not misrouting.
            store.pendingSystemRoute = nil
            store.appEnvironment?.sceneRegistry.clearPendingRoute()
            // Redeem validates the replacement session before closing the current account session.
            guard try await store.completeAuthentication(client: client, url: url, user: user, token: token) else { return }
            (store.appEnvironment?.activeStore ?? store).showToast("已配对 \(link.hostDisplay)")
        } catch {
            guard scope.isActive, store.serverSwitchAttempt == attempt else { return }
            store.connectionState = previousState
            let detail: String
            if let apiError = error as? HappyClawAPIError, apiError.knownCode == .pairCodeInvalid {
                let serverMessage = apiError.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                detail = serverMessage.isEmpty || !serverMessage.contains("配对码")
                    ? "配对码无效或已过期，请在网页端「设置 → 安全 → Apple 客户端扫码配对」重新生成二维码。"
                    : serverMessage
            } else {
                detail = error.localizedDescription
            }
            store.authError = detail
            store.showToast("配对失败：\(detail)")
        }
    }
}
