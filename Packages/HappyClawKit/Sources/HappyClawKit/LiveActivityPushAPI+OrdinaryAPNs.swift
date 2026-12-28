import Foundation

public extension HappyClawAPIClient {
    func unregisterBoundAPNsDeviceToken(
        _ deviceTokenHex: String,
        deviceSecret: String,
        bindingId: String,
        registrationId: String
    ) async throws {
        struct BoundUnregisterBody: Encodable {
            let device_token: String
            let device_secret: String
            let binding_id: String
            let registration_id: String
        }
        struct UnregisterResponse: Decodable { let success: Bool? }
        let _: UnregisterResponse = try await request(
            "POST",
            path: "/api/push/apns/unregister",
            body: BoundUnregisterBody(
                device_token: deviceTokenHex,
                device_secret: deviceSecret,
                binding_id: bindingId,
                registration_id: registrationId
            )
        )
    }

    internal func registerAPNsDeviceTokenAccordingToMode(
        _ deviceTokenHex: String,
        bundleId: String,
        environment: String,
        platform: String
    ) async -> APNsRegistrationResult {
        switch currentAPNsRegistrationMode() {
        case .unresolved:
            recordPendingOrdinaryAPNsRegistration(
                PendingOrdinaryAPNsRegistration(
                    deviceTokenHex: deviceTokenHex,
                    bundleId: bundleId,
                    environment: environment,
                    platform: platform
                )
            )
            return APNsRegistrationResult(
                serverAccepted: false,
                deferredPendingModeResolution: true,
                message: "等待设备绑定状态确认后自动同步 APNs 令牌"
            )
        case .revoked:
            clearPendingOrdinaryAPNsRegistration()
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "当前会话已撤销 APNs 令牌注册"
            )
        case .legacyConfirmed:
            return await sendAPNsRegisterRequest(
                deviceTokenHex: deviceTokenHex,
                bundleId: bundleId,
                environment: environment,
                platform: platform,
                identity: nil
            )
        case let .bound(identity):
            lastOrdinaryAPNsRegistrationAttempt = PendingOrdinaryAPNsRegistration(
                deviceTokenHex: deviceTokenHex,
                bundleId: bundleId,
                environment: environment,
                platform: platform
            )
            return await sendAPNsRegisterRequest(
                deviceTokenHex: deviceTokenHex,
                bundleId: bundleId,
                environment: environment,
                platform: platform,
                identity: identity
            )
        }
    }

    private func sendAPNsRegisterRequest(
        deviceTokenHex: String,
        bundleId: String,
        environment: String,
        platform: String,
        identity: APNsDeviceIdentity?
    ) async -> APNsRegistrationResult {
        struct RegisterBody: Encodable {
            let device_token: String
            let bundle_id: String
            let platform: String
            let environment: String
            let device_id: String?
            let device_secret: String?
            let binding_id: String?
        }
        struct RegisterResponse: Decodable {
            let success: Bool?
            let configured: Bool?
            let mode: String?
            let hide_preview: Bool?
            let replaced_previous_account: Bool?
            let hidePreview: Bool?
            let replacedPreviousAccount: Bool?
            let registration_id: String?
            let registrationId: String?
        }
        do {
            let response: RegisterResponse = try await request(
                "POST",
                path: "/api/push/apns/register",
                body: RegisterBody(
                    device_token: deviceTokenHex,
                    bundle_id: bundleId,
                    platform: platform,
                    environment: environment,
                    device_id: identity?.deviceId,
                    device_secret: identity?.deviceSecret,
                    binding_id: identity?.bindingId
                )
            )
            let hidePreview = response.hide_preview ?? response.hidePreview
            let replaced = response.replaced_previous_account ?? response.replacedPreviousAccount
            let registrationId = response.registration_id ?? response.registrationId
            if response.success == false {
                return APNsRegistrationResult(
                    serverAccepted: false,
                    serverConfigured: response.configured,
                    mode: response.mode,
                    hidePreview: hidePreview,
                    replacedPreviousAccount: replaced,
                    registrationId: registrationId,
                    message: "服务端拒绝了 APNs 设备令牌注册，请重新同步。"
                )
            }
            let modeSuffix = response.mode.map { "（\($0)）" } ?? ""
            let message = response.configured == false
                ? "设备令牌已保存，但服务端尚未配置 APNs 密钥（需设置 APNS_KEY_PATH / APNS_KEY_ID / APNS_TEAM_ID 或 APNS_RELAY_URL）"
                : "APNs 设备令牌已注册到服务端\(modeSuffix)"
            if let identity, let registrationId, !registrationId.isEmpty {
                recordBoundOrdinaryAPNsRegistration(
                    bindingId: identity.bindingId,
                    deviceTokenHex: deviceTokenHex,
                    registrationId: registrationId
                )
            }
            return APNsRegistrationResult(
                serverAccepted: true,
                serverConfigured: response.configured,
                mode: response.mode,
                hidePreview: hidePreview,
                replacedPreviousAccount: replaced,
                registrationId: registrationId,
                message: message + (replaced == true ? "（已从旧账号改绑至当前账号）" : "")
            )
        } catch let HappyClawAPIError.serverError(status, _, _, _, _) where status == 404 || status == 405 {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "设备已获取 APNs 令牌；当前服务端尚未启用 /api/push/apns/register 路由"
            )
        } catch {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "APNs 服务端同步暂未成功：\(error.localizedDescription)"
            )
        }
    }

    func setBoundOrdinaryAPNsRegisteredHandler(
        _ handler: (@Sendable (_ bindingId: String, _ deviceTokenHex: String, _ registrationId: String) -> Void)?
    ) {
        onBoundOrdinaryAPNsRegistered = handler
    }

    func boundOrdinaryAPNsRegistrationIds(forBindingId bindingId: String) -> [String: String] {
        boundOrdinaryAPNsRegistrationIds[bindingId] ?? [:]
    }

    /// Re-registers the session's last ordinary APNs token under the current `.bound(identity)` mode
    /// after a controlled rebind creates a new `bindingId` and wipes server-side token rows (RFC-0002 §2.3).
    func reRegisterLastOrdinaryAPNsTokenIfAvailable() async -> APNsRegistrationResult? {
        guard case .bound = currentAPNsRegistrationMode(),
              let last = lastOrdinaryAPNsRegistrationAttempt else { return nil }
        return await registerAPNsDeviceTokenAccordingToMode(
            last.deviceTokenHex,
            bundleId: last.bundleId,
            environment: last.environment,
            platform: last.platform
        )
    }

    internal func runSingleFlightAPNsFlush() async -> APNsRegistrationResult? {
        let task = Task<APNsRegistrationResult?, Never> { [self] in
            defer { self.clearInFlightAPNsFlushTaskIfMatching() }
            var lastResult: APNsRegistrationResult?
            while let pending = self.takePendingOrdinaryAPNsRegistrationIfFlushable() {
                let result = await self.registerAPNsDeviceTokenAccordingToMode(
                    pending.deviceTokenHex, bundleId: pending.bundleId, environment: pending.environment, platform: pending.platform
                )
                lastResult = result
                if !result.serverAccepted {
                    self.restorePendingOrdinaryAPNsRegistrationIfEmpty(pending)
                    break
                }
            }
            return lastResult
        }
        inFlightAPNsFlushTask = task
        return await task.value
    }

    private func clearInFlightAPNsFlushTaskIfMatching() {
        inFlightAPNsFlushTask = nil
    }

    private func takePendingOrdinaryAPNsRegistrationIfFlushable() -> PendingOrdinaryAPNsRegistration? {
        switch apnsRegistrationMode {
        case .legacyConfirmed, .bound:
            guard let pending = pendingOrdinaryAPNsToken else { return nil }
            pendingOrdinaryAPNsToken = nil
            return pending
        case .unresolved, .revoked:
            return nil
        }
    }

    private func restorePendingOrdinaryAPNsRegistrationIfEmpty(_ pending: PendingOrdinaryAPNsRegistration) {
        switch apnsRegistrationMode {
        case .legacyConfirmed, .bound:
            if pendingOrdinaryAPNsToken == nil {
                pendingOrdinaryAPNsToken = pending
            }
        case .unresolved, .revoked:
            break
        }
    }

    private func recordBoundOrdinaryAPNsRegistration(
        bindingId: String,
        deviceTokenHex: String,
        registrationId: String
    ) {
        guard !bindingId.isEmpty, !deviceTokenHex.isEmpty, !registrationId.isEmpty else { return }
        var map = boundOrdinaryAPNsRegistrationIds[bindingId] ?? [:]
        map[deviceTokenHex] = registrationId
        boundOrdinaryAPNsRegistrationIds[bindingId] = map
        onBoundOrdinaryAPNsRegistered?(bindingId, deviceTokenHex, registrationId)
    }
}
