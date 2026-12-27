import Foundation
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

@Suite("APNs health, registration and account status")
@MainActor
struct APNsPushHealthAndSessionTests {
    private let direct = APNsServerStatus(available: true, mode: "direct", deviceCount: 1)
    private let transferred = APNsRegistrationResult(
        serverAccepted: true, serverConfigured: true, mode: "relay",
        hidePreview: true, replacedPreviousAccount: true, message: "registered"
    )

    private func health(
        authorization: APNsPushCenter.AuthorizationState = .authorized,
        hasToken: Bool = true, capable: Bool = true,
        registration: APNsRegistrationResult? = nil, status: APNsServerStatus? = nil,
        error: String? = nil
    ) -> APNsPushHealthPresentation {
        APNsPushHealthPresentation.make(
            authorizationState: authorization, hasDeviceToken: hasToken, isBuildPushCapable: capable,
            lastRegistration: registration, serverStatus: status, serverLoadError: error
        )
    }

    @Test("Build and system authorization take precedence over server health")
    func authorization() {
        let incapable = health(capable: false, status: direct)
        #expect(incapable.level == .unavailable)
        #expect(incapable.diagnosticDetail == APNsPushCenter.missingEntitlementMessage)
        #expect(health(authorization: .notDetermined, status: direct).level == .notAsked)
        #expect(health(authorization: .unknown).level == .notAsked)
        let denied = health(authorization: .denied, status: direct)
        #expect(denied.level == .unavailable)
        #expect(denied.statusTitle == "通知已关闭")
        #expect(health(authorization: .provisional, status: direct).level == .healthy)
    }

    @Test("Healthy direct status and explicit or absent relay privacy policies")
    func channelAndPreview() {
        let healthy = health(status: direct)
        #expect(healthy.level == .healthy)
        #expect(healthy.statusTone == .success)
        #expect(healthy.channelModeLabel == "APNs 直连")
        #expect(healthy.deviceCountLabel == "1 台设备")
        #expect(healthy.showsServerSection)
        #expect(healthy.lastDeliveredLabel == "尚无送达记录")
        #expect(healthy.previewPolicyLabel == nil)
        #expect(healthy.reassignmentNotice == nil)
        let hidden = health(status: APNsServerStatus(available: true, mode: "relay", hidePreview: true, deviceCount: 2))
        #expect(hidden.channelModeLabel == "中继转发")
        #expect(hidden.previewPolicyLabel == "中继已隐藏通知预览")
        let visible = health(status: APNsServerStatus(available: true, mode: "relay", hidePreview: false, deviceCount: 2))
        #expect(visible.previewPolicyLabel == "显示通知预览")
        let legacy = APNsServerStatus(available: true, mode: "relay", deviceCount: 2)
        #expect(!legacy.reportsPreviewPolicy)
        #expect(health(status: legacy).previewPolicyLabel == nil)
        #expect(health(registration: transferred, status: legacy).previewPolicyLabel == nil)
    }

    @Test("Unconfigured, tokenless and empty-account states give distinct recovery guidance")
    func warningStates() {
        let unconfigured = health(registration: transferred, status: APNsServerStatus(available: false, hidePreview: true))
        #expect(unconfigured.level == .warning)
        #expect(unconfigured.statusTitle == "服务端未配置")
        #expect(unconfigured.channelModeLabel == "未配置")
        #expect(unconfigured.previewPolicyLabel == nil)
        let empty = APNsServerStatus(available: true, deviceCount: 0)
        let tokenless = health(hasToken: false, status: empty)
        #expect(tokenless.level == .warning)
        #expect(tokenless.statusTitle == "等待设备令牌")
        let missing = health(registration: transferred, status: empty)
        #expect(missing.level == .warning)
        #expect(missing.statusTone == .warning)
        #expect(missing.statusTitle == "当前账号未登记设备")
        #expect(missing.diagnosticDetail == "请点击「重新同步 APNs 令牌」将当前设备绑定到此账号。")
        #expect(missing.lastDeliveredLabel == nil)
        let failed = health(status: empty, error: "offline")
        #expect(failed.level == .unknown)
        #expect(failed.diagnosticDetail?.contains("offline") == true)
        #expect(failed.showsServerSection)
    }

    @Test("Missing status route degrades silently and registration rejection never announces a transfer")
    func registrationFallback() {
        let unsupported = health()
        #expect(!unsupported.showsServerSection)
        #expect(unsupported.level == .unknown)
        #expect(unsupported.diagnosticDetail == nil)
        let fallback = health(registration: transferred)
        #expect(!fallback.showsServerSection)
        #expect(fallback.level == .healthy)
        #expect(fallback.previewPolicyLabel == "中继已隐藏通知预览")
        #expect(fallback.reassignmentNotice?.contains("改绑到当前账号") == true)
        let rejected = APNsRegistrationResult(
            serverAccepted: false, serverConfigured: true, replacedPreviousAccount: true, message: "rejected"
        )
        let result = health(registration: rejected, status: direct)
        #expect(result.level == .warning)
        #expect(result.statusTitle == "令牌未同步")
        #expect(result.diagnosticDetail == "rejected")
        #expect(result.reassignmentNotice == nil)
        #expect(health(error: "offline").showsServerSection)
    }

    @Test("Latest successful delivery uses absolute ISO timestamps and ignores invalid values")
    func deliveryTime() {
        let latest = "2026-12-20T23:30:00.500Z"
        let status = APNsServerStatus(available: true, devices: [
            APNsRegisteredDevice(deviceTokenPreview: "A", lastSuccessAt: latest),
            APNsRegisteredDevice(deviceTokenPreview: "B", lastSuccessAt: "2026-12-21T01:00:00+08:00"),
            APNsRegisteredDevice(deviceTokenPreview: "C", lastSuccessAt: "not a timestamp")
        ])
        #expect(health(status: status).lastDeliveredLabel == LocalDateTimeFormatter.string(from: latest))
    }

    private func defaults() throws -> UserDefaults {
        try #require(TestDefaults.suite(named: "io.happyclaw.push-health.\(UUID().uuidString)"))
    }

    private func session(transport: StubHTTPTransport) throws -> AccountSession {
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: try defaults(), cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, autoRestore: false, enableWebSocket: false
        )
        let url = try #require(URL(string: "https://push.example"))
        let account = AccountSession(serverURL: url.absoluteString, username: "alex", transports: store.transports, store: store)
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "test", enableResponseCache: false)
        store.currentUser = UserPublic(id: "id", username: "alex")
        return account
    }

    @Test("Account status distinguishes an available endpoint, a missing route and a server failure",
          arguments: [200, 404, 500])
    func loadStatus(code: Int) async throws {
        let transport = StubHTTPTransport { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/api/push/apns/status")
            let body = code == 200
                ? #"{"available":true,"mode":"direct","device_count":1}"#
                : #"{"error":"unavailable"}"#
            return StubHTTPTransport.response(for: request, status: code, body: body)
        }
        let account = try session(transport: transport)
        let outcome = await account.fetchAPNsServerStatus()
        await account.close(reason: .cancelled).value
        switch code {
        case 200:
            #expect(outcome == .available(direct))
        case 404:
            #expect(outcome == .unsupported)
        default:
            guard case let .failed(message) = outcome else {
                Issue.record("Server failure was not reported")
                return
            }
            #expect(!message.isEmpty)
        }
    }

    @Test("Guest, cancelled and closed sessions never fetch status")
    func unavailableSessions() async throws {
        let account = try session(transport: StubHTTPTransport { request in
            Issue.record("Unexpected status request")
            return StubHTTPTransport.response(for: request, body: "{}")
        })
        account.store.currentUser = UserPublic(id: "guest", username: "guest", role: "guest")
        let guest = await account.fetchAPNsServerStatus()
        #expect(guest == .unsupported)
        account.store.currentUser = UserPublic(id: "id", username: "alex")
        let task = Task { @MainActor in await account.fetchAPNsServerStatus() }
        task.cancel()
        let cancelled = await task.value
        #expect(cancelled == .unsupported)
        await account.close(reason: .cancelled).value
        let closed = await account.fetchAPNsServerStatus()
        #expect(closed == .unsupported)
    }

    @Test("Token refresh keeps same-token status and drops stale reassignment on rotation before sync")
    func tokenRotation() throws {
        let center = APNsPushCenter(userDefaults: try defaults())
        center.handleRegisteredDeviceToken(Data([0x01]))
        center.applyRegistrationResult(transferred)
        center.handleRegisteredDeviceToken(Data([0x01]))
        #expect(center.lastRegistrationResult == transferred)
        var received: String?
        center.onTokenReceived = { [weak center] token in
            received = token
            #expect(center?.lastRegistrationResult == nil)
        }
        center.handleRegisteredDeviceToken(Data([0xab, 0x02]))
        #expect(received == "ab02")
        #expect(center.deviceTokenHex == received)
        #expect(center.lastRegistrationResult == nil)
    }
}
