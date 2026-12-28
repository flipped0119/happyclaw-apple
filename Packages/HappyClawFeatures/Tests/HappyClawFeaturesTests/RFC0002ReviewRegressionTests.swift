import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class ReviewRegKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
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

private final class ReviewRegCredStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(stored: ServerCredentials? = nil) { self.stored = stored }

    func save(_ credentials: ServerCredentials) throws { lock.withLock { stored = credentials } }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult {
        lock.withLock { stored.map { .found($0) } ?? .absent }
    }
    func load(authenticationContext: AnyObject?) -> ServerCredentials? { load() }
    func loadUnprotected() -> ServerCredentials? { load() }
    func clear() { lock.withLock { stored = nil } }
}

private final class ReviewRegDummyEventConnection: EventTransportConnection, @unchecked Sendable {
    func open() async throws {}
    func receive() async throws -> EventTransportFrame { throw CancellationError() }
    func close() {}
}

@MainActor
private final class ReviewRegSpyLiveActivityHook: AccountSessionFleetFrameConsuming {
    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot = .unavailable
    func startAndReconcile() async {}
    func handleFleetSignal(reason: String) async {}
    func handlePolicyOrPreferenceChange() async {}
    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async {}
    func prepareForClose(reason: AccountCloseReason) {}
    func stop(reason: AccountCloseReason) async {}
}

@MainActor
private func reviewRegSettle(maxYields: Int = 150, until condition: () -> Bool) async {
    for _ in 0..<maxYields {
        if condition() { return }
        await Task.yield()
    }
}

private func reviewRegPolicyJSON(rev: Int, epoch: Int, mode: String, leaseUntilMs: Int64) -> String {
    """
    {"policy_revision":\(rev),"privacy_epoch":\(epoch),"privacy_mode":"\(mode)","full_preview_lease_until_ms":\(leaseUntilMs),"global_hide_preview":false,"badge_enabled":false,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}
    """
}

private func reviewRegResponse(_ req: URLRequest, status: Int = 200, body: String) -> (Data, HTTPURLResponse) {
    StubHTTPTransport.response(for: req, status: status, body: body)
}

@Suite("RFC-0002 Pre-Merge Review Regressions", .serialized)
@MainActor
struct RFC0002ReviewRegressionTests {
    @Test("Post-activation ordinary APNs registration persists registration_id and unregisters via bound path on sign-out")
    func postActivationOrdinaryAPNsRegistrationIdUnregistersOnSignOut() async throws {
        let suite = "io.happyclaw.revreg.postact.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-revreg-postact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let bindingId = "44444444-5555-4666-8777-888888888888"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let tokenHex = String(repeating: "cd", count: 32)
        let unregisterPayloads = LockedBox<[[String: Any]]>([])
        let requestOrder = LockedBox<[String]>([])

        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            requestOrder.withLock { $0.append("\(method) \(path)") }
            switch (method, path) {
            case ("GET", "/api/push/apns/status"):
                return reviewRegResponse(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return reviewRegResponse(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(reviewRegPolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseUntilMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                return reviewRegResponse(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(reviewRegPolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            case ("POST", "/api/push/apns/register"):
                return reviewRegResponse(req, body: #"{"success":true,"configured":true,"mode":"direct","registration_id":"reg-post-act-99"}"#)
            case ("POST", "/api/push/apns/unregister"):
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    unregisterPayloads.withLock { $0.append(json) }
                }
                return reviewRegResponse(req, body: #"{"success":true}"#)
            case ("DELETE", "/api/push/apns/live-activity/token"):
                return reviewRegResponse(req, body: #"{"success":true,"removed":0,"binding_token_revision":1}"#)
            case ("POST", "/api/auth/logout"):
                return reviewRegResponse(req, body: #"{"ok":true}"#)
            default:
                return reviewRegResponse(req, body: "{}")
            }
        }

        let backing = ReviewRegKeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let lock = AppLockCoordinator(userDefaults: defaults)

        let env = AppEnvironment(
            keychain: ReviewRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in ReviewRegDummyEventConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: bindingStore,
            appLock: lock,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in ReviewRegSpyLiveActivityHook() }
        )

        let url = try #require(URL(string: "https://postact.example.com"))
        let user = UserPublic(id: "u-post", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await reviewRegSettle { policy.activationState == .registered }
        #expect(policy.activationState == .registered)

        // Register ordinary APNs token AFTER activation has already completed.
        let regResult = await client.registerAPNsDeviceToken(tokenHex, bundleId: "io.happyclaw", environment: "production")
        #expect(regResult.serverAccepted)
        await reviewRegSettle {
            policy.currentBindingRecord()?.ordinaryRegistrationId(bindingId: bindingId, token: tokenHex) == "reg-post-act-99"
        }
        #expect(policy.currentBindingRecord()?.ordinaryRegistrationId(bindingId: bindingId, token: tokenHex) == "reg-post-act-99")

        // Sign out: must invoke POST /api/push/apns/unregister with bound registration_id BEFORE logout.
        let closeTask = env.closeCurrentSession(reason: .signOut())
        await closeTask?.value

        let payloads = unregisterPayloads.withLock { $0 }
        let matched = payloads.first { ($0["device_token"] as? String) == tokenHex }
        #expect(matched?["binding_id"] as? String == bindingId)
        #expect(matched?["registration_id"] as? String == "reg-post-act-99")
        #expect((matched?["device_secret"] as? String)?.isEmpty == false)

        let order = requestOrder.withLock { $0 }
        let unregIdx = try #require(order.firstIndex(of: "POST /api/push/apns/unregister"))
        let logoutIdx = try #require(order.firstIndex(of: "POST /api/auth/logout"))
        #expect(unregIdx < logoutIdx)
    }

    @Test("Cold-launch V2 notification approval awaits in-flight device binding instead of failing closed")
    func coldLaunchV2NotificationActionAwaitsBindingIdentity() async throws {
        let suite = "io.happyclaw.revreg.coldv2.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-revreg-coldv2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let serverURL = "https://coldv2.example.com"
        let normalized = ServerURLPolicy.normalize(serverURL)
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: "u-v2")
        let bindingId = "55555555-6666-4777-8888-999999999999"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let actionSentCount = LockedBox<Int>(0)

        let statusGate = LockedBox<(entered: Bool, released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, false, nil))
        let releaseStatusGate: @Sendable () -> Void = {
            let cont = statusGate.withLock { state -> CheckedContinuation<Void, Never>? in
                state.released = true
                let c = state.cont
                state.cont = nil
                return c
            }
            cont?.resume()
        }
        defer { releaseStatusGate() }
        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            switch (method, path) {
            case ("GET", "/api/push/apns/status"):
                // Hold GET /status open deterministically until the V2 notification action starts waiting.
                await withCheckedContinuation { cont in
                    let resumeNow = statusGate.withLock { state -> Bool in
                        state.entered = true
                        if state.released { return true }
                        state.cont = cont
                        return false
                    }
                    if resumeNow { cont.resume() }
                }
                return reviewRegResponse(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return reviewRegResponse(req, body: """
                {"success":true,"reused":true,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(reviewRegPolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            case ("POST", "/api/work-items/wi-cold-1/notification-action"):
                actionSentCount.withLock { $0 += 1 }
                return reviewRegResponse(req, body: #"{"success":true}"#)
            default:
                return reviewRegResponse(req, body: "{}")
            }
        }

        let backing = ReviewRegKeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let lock = AppLockCoordinator(userDefaults: defaults)

        let env = AppEnvironment(
            keychain: ReviewRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in ReviewRegDummyEventConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: bindingStore,
            appLock: lock,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in ReviewRegSpyLiveActivityHook() }
        )

        let url = try #require(URL(string: serverURL))
        let user = UserPublic(id: "u-v2", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        // Wait until activation is parked inside GET /status with binding not completed yet.
        await reviewRegSettle(maxYields: 500) { statusGate.withLock { $0.entered } }
        #expect(policy.currentBindingIdentity == nil)

        let claimsJSON = """
        {"v":2,"workItemId":"wi-cold-1","ver":3,"accountHash":"\(accountHash)","bindingId":"\(bindingId)","deviceId":"dev-cold-1","userId":"u-v2","keyGen":1,"exp":\(Int64(nowDate.timeIntervalSince1970) + 3600)}
        """
        let encodedClaims = Data(claimsJSON.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let request = PushWorkItemActionRequest(
            workItemId: "wi-cold-1",
            kind: .approve,
            isVersionedV2: true,
            expectedVersion: 3,
            approvalToken: "\(encodedClaims).fakesignature",
            accountHash: accountHash,
            bindingTag: bindingTag
        )
        let actionTask = Task { @MainActor in
            await env.handlePushWorkItemAction(
                request,
                appLock: lock,
                postBackgroundFallbackNotification: { _, _, _ in }
            )
        }
        await Task.yield()
        releaseStatusGate()
        let outcome = await actionTask.value
        #expect(outcome == .succeeded(workItemId: "wi-cold-1", approve: true))
        #expect(actionSentCount.withLock { $0 } == 1)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("Background task refresh reports .failed on HTTP 500 and AppLockSecurityBridge preserves .distantPast when both domains are nil")
    func backgroundTasksOutcomeAndPersistedSnapshotFreshnessIsolation() async throws {
        let suite = "io.happyclaw.revreg.bgtasks.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-revreg-bg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let failTasks = LockedBox<Bool>(true)
        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            if path.contains("/background-tasks") {
                if failTasks.withLock({ $0 }) {
                    return reviewRegResponse(req, status: 500, body: #"{"error":"internal"}"#)
                }
                return reviewRegResponse(req, body: #"{"tasks":[]}"#)
            }
            return reviewRegResponse(req, body: "{}")
        }

        let env = AppEnvironment(
            keychain: ReviewRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let url = try #require(URL(string: "https://bg.example.com"))
        let user = UserPublic(id: "u-bg", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)

        let key = SessionAddress.runtimeJid(workspaceJid: "ws:main", sessionId: "sess-1")
        let failedOutcome = await session.refreshVisibleBackgroundTasksWithOutcome(keys: [key], force: true)
        #expect(failedOutcome == .failed)

        failTasks.withLock { $0 = false }
        let okOutcome = await session.refreshVisibleBackgroundTasksWithOutcome(keys: [key], force: true)
        #expect(okOutcome == .fetchedFresh)

        // AppLockSecurityBridge must NOT forge `updatedAt = now` when both domain timestamps are nil.
        let lock = AppLockCoordinator(userDefaults: defaults)
        let emptyBase = HCSystemSnapshot(
            schemaVersion: HCSystemSnapshot.currentSchemaVersion,
            updatedAt: .distantPast,
            statusUpdatedAt: nil,
            activityUpdatedAt: nil,
            persistedAt: .distantPast,
            connectionStatus: .connected,
            running: 0,
            pending: 0
        )
        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let persisted = AppLockSecurityBridge.makePersistedSnapshot(base: emptyBase, appLock: lock, now: nowDate)
        #expect(persisted.updatedAt == .distantPast)
        #expect(persisted.statusUpdatedAt == nil)
        #expect(persisted.activityUpdatedAt == nil)
        #expect(persisted.persistedAt == nowDate)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("handleSilentPushSignal returns .failed promptly when refresh exceeds deadline without committing syncRev")
    func silentPushDeadlineReturnsFailedPromptlyWithoutHanging() async throws {
        let suite = "io.happyclaw.revreg.deadline.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-revreg-dead-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let shouldHang = LockedBox<Bool>(false)
        let hangState = LockedBox<(cancelled: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))
        let releaseHangWaiters: @Sendable () -> Void = {
            let pending = hangState.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.cancelled = true
                let list = state.waiters
                state.waiters.removeAll()
                return list
            }
            pending.forEach { $0.resume() }
        }
        defer { releaseHangWaiters() }
        let transport = StubHTTPTransport { req in
            if shouldHang.withLock({ $0 }) {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        let resumeImmediately = hangState.withLock { state -> Bool in
                            if state.cancelled { return true }
                            state.waiters.append(cont)
                            return false
                        }
                        if resumeImmediately { cont.resume() }
                    }
                } onCancel: {
                    releaseHangWaiters()
                }
            }
            return reviewRegResponse(req, body: #"{"groups":{},"sessions":[],"questions":[],"items":[],"tasks":[],"automations":[],"runs":[]}"#)
        }

        let env = AppEnvironment(
            keychain: ReviewRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let url = try #require(URL(string: "https://deadline.example.com"))
        let user = UserPublic(id: "u-dead", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)

        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: "https://deadline.example.com", userId: "u-dead")
        shouldHang.withLock { $0 = true }

        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: accountHash, syncRev: 77),
            deadline: .milliseconds(120),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) }
        )
        let elapsed = start.duration(to: clock.now)

        #expect(outcome == .failed)
        #expect(elapsed < .seconds(2))
        #expect(env.lastCommittedSilentPushSyncRev(for: accountHash) == nil)

        shouldHang.withLock { $0 = false }
        releaseHangWaiters()

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("Cold-launch already-redacted privacy gate does not monotonically bump minAllowedPrivacyEpoch")
    func coldLaunchRedactedGateDoesNotBumpEpochWhenAlreadyRedacted() async throws {
        let suite = "io.happyclaw.revreg.epoch.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-revreg-epoch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let nowMs = Int64(nowDate.timeIntervalSince1970 * 1_000)
        let leaseUntilMs = nowMs + 86_400_000 * 7
        let serverURL = "https://epoch.example.com"
        let normalized = ServerURLPolicy.normalize(serverURL)
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: "u-epoch")
        let bindingId = "66666666-7777-4888-8999-aaaaaaaaaaaa"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)

        let backing = ReviewRegKeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        var persisted = APNsPersistedBindingRecord(normalizedServerURL: normalized)
        persisted.bindingEpoch = 2
        persisted.userId = "u-epoch"
        persisted.accountHash = accountHash
        persisted.bindingId = bindingId
        persisted.bindingTag = bindingTag
        persisted.serverGeneration = 1
        persisted.minAllowedPrivacyEpoch = 3
        persisted.confirmedPolicySummary = ConfirmedDevicePolicy(
            policyRevision: 4, privacyEpoch: 3, privacyMode: .redacted,
            fullPreviewLeaseUntilMs: nil, globalHidePreview: true,
            badgeEnabled: false, timeSensitiveEnabled: false,
            liveActivityEnabled: true, supportsVersionedWorkItemActions: true
        )
        try bindingStore.save(persisted)

        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        try gateCache.write(
            HCFleetLocalPrivacyGate(
                accountHash: accountHash, bindingTag: bindingTag, privacyGeneration: 1,
                minAllowedPrivacyEpoch: 3, redacted: true, allowedFleetInstanceIds: [],
                revokedFleetInstanceIds: [], leaseExpiresAtMs: 0, updatedAtMs: nowMs
            ),
            to: dir
        )

        let transport = StubHTTPTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/api/auth/me"):
                return reviewRegResponse(req, body: #"{"user":{"id":"u-epoch","username":"alice","role":"admin","status":"active"}}"#)
            case ("GET", "/api/push/apns/status"):
                return reviewRegResponse(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":true}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return reviewRegResponse(req, body: """
                {"success":true,"reused":true,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":2,"server_generation":1,"binding_token_revision":5,"policy":{"policy_revision":4,"privacy_epoch":3,"privacy_mode":"redacted","full_preview_lease_until_ms":null,"global_hide_preview":true,"badge_enabled":false,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                return reviewRegResponse(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(reviewRegPolicyJSON(rev: 5, epoch: 3, mode: "redacted", leaseUntilMs: leaseUntilMs))}
                """)
            default:
                return reviewRegResponse(req, body: "{}")
            }
        }

        let lock = AppLockCoordinator(userDefaults: defaults)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let env = AppEnvironment(
            keychain: ReviewRegCredStore(stored: ServerCredentials(serverURL: serverURL, username: "alice", sessionToken: "tok")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in ReviewRegDummyEventConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: bindingStore,
            appLock: lock,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in ReviewRegSpyLiveActivityHook() }
        )

        let restoreTask = try #require(env.restoreSavedAccountSession())
        await restoreTask.value
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await reviewRegSettle { policy.activationState == .registered }

        #expect(policy.localMinAllowedPrivacyEpoch == 3)
        #expect(bindingStore.load(forNormalizedServerURL: normalized)?.minAllowedPrivacyEpoch == 3)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("LiveActivity teardown uses latest bindingTokenRevision instead of stale initial value")
    func liveActivityTeardownUsesLatestBindingTokenRevision() async throws {
        let suite = "io.happyclaw.revreg.rev.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-revreg-rev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let bindingId = "77777777-8888-4999-8aaa-bbbbbbbbbbbb"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let seenDeleteRevisions = LockedBox<[Int]>([])

        let transport = StubHTTPTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/api/push/apns/status"):
                return reviewRegResponse(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return reviewRegResponse(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":2,"policy":\(reviewRegPolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            case ("DELETE", "/api/push/apns/live-activity/token"):
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let rev = json["expected_binding_token_revision"] as? Int {
                    seenDeleteRevisions.withLock { $0.append(rev) }
                }
                return reviewRegResponse(req, body: #"{"success":true,"removed":1,"binding_token_revision":10}"#)
            case ("POST", "/api/auth/logout"):
                return reviewRegResponse(req, body: #"{"ok":true}"#)
            default:
                return reviewRegResponse(req, body: "{}")
            }
        }

        let backing = ReviewRegKeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let lock = AppLockCoordinator(userDefaults: defaults)

        let env = AppEnvironment(
            keychain: ReviewRegCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in ReviewRegDummyEventConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: bindingStore,
            appLock: lock,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in ReviewRegSpyLiveActivityHook() }
        )

        let url = try #require(URL(string: "https://rev.example.com"))
        let user = UserPublic(id: "u-rev", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await reviewRegSettle { policy.activationState == .registered }
        #expect(policy.lastBindingTokenRevision == 2)

        // Simulate a later token sync bumping bindingTokenRevision to 9 before sign-out.
        policy.updateBindingTokenRevision(9)
        let closeTask = env.closeCurrentSession(reason: .signOut())
        await closeTask?.value

        #expect(seenDeleteRevisions.withLock { $0 } == [9])
    }
}
