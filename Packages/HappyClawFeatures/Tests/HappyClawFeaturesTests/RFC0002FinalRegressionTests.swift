import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class FinalRegKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    private func key(_ q: [String: Any]) -> String {
        "\(q[kSecAttrService as String] as? String ?? "")|\(q[kSecAttrAccount as String] as? String ?? "")"
    }

    func add(_ query: [String: Any]) -> OSStatus {
        guard let data = query[kSecValueData as String] as? Data else { return errSecParam }
        let k = key(query)
        return lock.withLock {
            if storage[k] != nil { return errSecDuplicateItem }
            storage[k] = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        let k = key(query)
        return lock.withLock {
            guard storage[k] != nil else { return errSecItemNotFound }
            storage[k] = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        let k = key(query)
        return lock.withLock {
            guard let data = storage[k] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as AnyObject)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let k = key(query)
        return lock.withLock {
            storage.removeValue(forKey: k)
            return errSecSuccess
        }
    }

    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        (nil, errSecUnimplemented)
    }
}

private final class FinalRegCredStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult { .absent }
    func load(authenticationContext: AnyObject?) -> ServerCredentials? { nil }
    func loadUnprotected() -> ServerCredentials? { nil }
    func clear() {}
}

private final class FinalRegDummyConnection: EventTransportConnection, @unchecked Sendable {
    func open() async throws {}
    func receive() async throws -> EventTransportFrame { throw CancellationError() }
    func close() {}
}

@MainActor
private final class FinalRegOrderedLiveActivitySpy: AccountSessionFleetFrameConsuming {
    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot = .unavailable
    private let onPolicyChange: @MainActor () -> Void
    init(onPolicyChange: @escaping @MainActor () -> Void = {}) { self.onPolicyChange = onPolicyChange }
    func startAndReconcile() async {}
    func handleFleetSignal(reason: String) async {}
    func handlePolicyOrPreferenceChange() async { onPolicyChange() }
    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async {}
    func prepareForClose(reason: AccountCloseReason) {}
    func stop(reason: AccountCloseReason) async {}
}

@MainActor
private func finalRegSettle(maxYields: Int = 250, until condition: () -> Bool) async {
    for _ in 0..<maxYields {
        if condition() { return }
        await Task.yield()
    }
}

private func finalRegPolicyJSON(rev: Int, epoch: Int, mode: String, leaseUntilMs: Int64) -> String {
    """
    {"policy_revision":\(rev),"privacy_epoch":\(epoch),"privacy_mode":"\(mode)","full_preview_lease_until_ms":\(leaseUntilMs),"global_hide_preview":false,"badge_enabled":false,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}
    """
}

private func finalRegResponse(_ req: URLRequest, status: Int = 200, body: String) -> (Data, HTTPURLResponse) {
    StubHTTPTransport.response(for: req, status: status, body: body)
}

@Suite("RFC-0002 Final Pre-Merge Regressions", .serialized)
@MainActor
struct RFC0002FinalRegressionTests {
    @Test("Incomplete activation after transient 503 recovers on foreground resume and WebSocket reconnect without NWPathMonitor")
    func incompleteActivationRetriesOnForegroundResumeAndWebSocketReconnectAfter503() async throws {
        for recoveryTrigger in ["didResume", "wsConnected"] {
            let suite = "io.happyclaw.finalreg.503.\(recoveryTrigger).\(UUID().uuidString)"
            let defaults = try #require(TestDefaults.suite(named: suite))
            defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-final-503-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
            let leaseMs = Int64((1_766_880_000 + 86_400 * 7) * 1_000)
            let bindingId = "12121212-3434-4565-8787-909090909090"
            let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
            let failStatus = LockedBox<Bool>(true)
            let statusCalls = LockedBox<Int>(0)

            let transport = StubHTTPTransport { req in
                switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
                case ("GET", "/api/push/apns/status"):
                    statusCalls.withLock { $0 += 1 }
                    if failStatus.withLock({ $0 }) {
                        return finalRegResponse(req, status: 503, body: #"{"error":"unavailable"}"#)
                    }
                    return finalRegResponse(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
                case ("POST", "/api/push/apns/device-bind"):
                    return finalRegResponse(req, body: """
                    {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(finalRegPolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseMs))}
                    """)
                case ("PUT", "/api/push/apns/device-policy"):
                    return finalRegResponse(req, body: """
                    {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(finalRegPolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseMs))}
                    """)
                default:
                    return finalRegResponse(req, body: "{}")
                }
            }

            let env = AppEnvironment(
                keychain: FinalRegCredStore(),
                userDefaults: defaults,
                cloudStore: InMemoryKeyValueCloudStore(),
                httpTransport: transport,
                eventTransport: ClosureEventTransport { _ in FinalRegDummyConnection() },
                stateCacheDirectory: dir,
                isNetworkSatisfied: { true },
                now: { nowDate },
                autoRestore: false,
                enableWebSocket: false,
                registerAsActive: false,
                wireSystemServices: false
            )
            env.configureLiveActivityWiring(
                bindingStore: APNsBindingKeychainStore(backing: FinalRegKeychainBacking()),
                appLock: AppLockCoordinator(userDefaults: defaults),
                privacyGateCache: HCFleetLocalPrivacyGateCache(directory: dir),
                snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) },
                reloadWidgetTimelines: {},
                coordinatorFactory: { _, _ in FinalRegOrderedLiveActivitySpy() }
            )

            let url = try #require(URL(string: "https://recover503.example.com"))
            let user = UserPublic(id: "u-503", username: "alice", role: "admin")
            let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
            #expect(try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok"))
            let session = try #require(env.currentSession)
            let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)

            // Wait for initial 503 attempt to settle in `.authenticated` (not downgraded to `.legacyConfirmed`).
            await finalRegSettle { statusCalls.withLock { $0 } >= 1 && policy.activeActivationTask == nil }
            #expect(policy.activationState == .authenticated)

            // Server recovers; trigger either foreground resume or WS reconnect (no NWPathMonitor callback).
            failStatus.withLock { $0 = false }
            if recoveryTrigger == "didResume" {
                AppStoreSyncExecutor(store: session.store).didResume()
            } else {
                SocketEventProjector(store: session.store).applyCommittedSocketEvent(.connected(resuming: false))
            }

            await finalRegSettle { policy.activationState == .registered }
            #expect(policy.activationState == .registered)
            #expect(policy.canPublishPlaintext())

            let closeTask = env.closeCurrentSession(reason: .cancelled)
            await closeTask?.value
        }
    }

    @Test("Enabling App Lock calls local teardown while pendingPolicySync is true, pushes PUT /device-policy(redacted) before post-PUT reconcile")
    func appLockEnablePushesRedactedPolicyBeforePostPutReconcile() async throws {
        let suite = "io.happyclaw.finalreg.lockorder.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-final-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseMs = Int64((1_766_880_000 + 86_400 * 7) * 1_000)
        let bindingId = "34343434-5656-4787-8989-abababababab"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let events = LockedBox<[String]>([])
        let recording = LockedBox<Bool>(false)

        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if recording.withLock({ $0 }) && method == "PUT" && path == "/api/push/apns/device-policy" {
                events.withLock { $0.append("PUT /device-policy") }
            }
            switch (method, path) {
            case ("GET", "/api/push/apns/status"):
                return finalRegResponse(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return finalRegResponse(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(finalRegPolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                let reqJson = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let rev = (reqJson?["policy_revision"] as? Int) ?? 1
                let epoch = (reqJson?["minimum_privacy_epoch"] as? Int) ?? 2
                let mode = (reqJson?["privacy_mode"] as? String) ?? "full"
                return finalRegResponse(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(finalRegPolicyJSON(rev: rev, epoch: epoch, mode: mode, leaseUntilMs: leaseMs))}
                """)
            default:
                return finalRegResponse(req, body: "{}")
            }
        }

        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let env = AppEnvironment(
            keychain: FinalRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in FinalRegDummyConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: APNsBindingKeychainStore(backing: FinalRegKeychainBacking()),
            appLock: lock,
            privacyGateCache: HCFleetLocalPrivacyGateCache(directory: dir),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, policy in
                FinalRegOrderedLiveActivitySpy {
                    if recording.withLock({ $0 }) {
                        events.withLock { $0.append("handlePolicyChange(pending=\(policy.pendingPolicySync))") }
                    }
                }
            }
        )

        let url = try #require(URL(string: "https://lockorder.example.com"))
        let user = UserPublic(id: "u-lock", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        #expect(try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok"))
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await finalRegSettle { policy.activationState == .registered }

        recording.withLock { $0 = true }
        #expect(await lock.setEnabled(true))
        await policy.handleAppLockToggle(enabled: true)

        // Exact order: local teardown with pendingPolicySync == true -> PUT /device-policy -> post-PUT reconcile with pendingPolicySync == false.
        #expect(events.withLock { $0 } == [
            "handlePolicyChange(pending=true)",
            "PUT /device-policy",
            "handlePolicyChange(pending=false)",
        ])

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("Cold-launch ControlWidget routeSystemActionForIntent succeeds when deferred before scene .active and preserves HCSystemRouteTrigger")
    func coldLaunchControlWidgetIntentDefersCleanlyWithoutThrowingAndPreservesTrigger() async throws {
        let suite = "io.happyclaw.finalreg.intentdefer.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-final-intent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let transport = StubHTTPTransport { req in finalRegResponse(req, body: "{}") }
        let lock = AppLockCoordinator(userDefaults: defaults)
        let env = AppEnvironment(
            keychain: FinalRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        // Signed-out must return false (so HappyClawIntentRouter throws unavailable).
        let signedOutResult = await env.routeSystemActionForIntent(
            .voiceAsk(workspace: nil),
            send: false,
            appLock: lock,
            trigger: .trustedAppIntent(now: nowDate)
        )
        #expect(!signedOutResult)

        // Sign in with NO active scene yet (cold launch from Control Center before SwiftUI scene reports `.active`).
        let url = try #require(URL(string: "https://intent.example.com"))
        let user = UserPublic(id: "u-int", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        #expect(try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok"))
        let session = try #require(env.currentSession)
        #expect(!env.sceneRegistry.hasForegroundScene)

        let trigger = HCSystemRouteTrigger.trustedAppIntent(now: nowDate)
        let deferredOk = await env.routeSystemActionForIntent(
            .voiceAsk(workspace: nil),
            send: false,
            appLock: lock,
            trigger: trigger
        )
        #expect(deferredOk)
        let pending = try #require(env.sceneRegistry.pendingRouteEntry(for: session.id))
        #expect(pending.route == .voiceAsk(workspace: nil))
        #expect(pending.trigger?.source == .trustedAppIntent)
        #expect(pending.trigger?.sessionUUID == session.id.rawValue)
        #expect(pending.trigger?.expiresAt == trigger.expiresAt)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }
}
