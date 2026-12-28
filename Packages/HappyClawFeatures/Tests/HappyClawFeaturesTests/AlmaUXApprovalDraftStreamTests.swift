import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@preconcurrency import UserNotifications
@testable import HappyClawFeatures

private final class InMemoryKeychainSecItemBackingForAlma: KeychainSecItemBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    private func key(for query: [String: Any]) -> String {
        "\(query[kSecAttrService as String] as? String ?? "")|\(query[kSecAttrAccount as String] as? String ?? "")"
    }

    func add(_ query: [String: Any]) -> OSStatus {
        guard let data = query[kSecValueData as String] as? Data else { return errSecParam }
        let k = key(for: query)
        return lock.withLock {
            if items[k] != nil { return errSecDuplicateItem }
            items[k] = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        let k = key(for: query)
        return lock.withLock {
            guard items[k] != nil else { return errSecItemNotFound }
            items[k] = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        let k = key(for: query)
        return lock.withLock {
            guard let data = items[k] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as AnyObject)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let k = key(for: query)
        return lock.withLock {
            items.removeValue(forKey: k)
            return errSecSuccess
        }
    }

    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        (nil, errSecUnimplemented)
    }
}

private final class AlmaUXTestCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) { self.stored = initial }
    func save(_ credentials: ServerCredentials) throws { lock.withLock { stored = credentials } }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func clear() { lock.withLock { stored = nil } }
}

private func almaUXJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

@Suite("Alma iOS UX — Approvals, Draft Recovery, Measurement & Streaming Stability", .timeLimit(.minutes(1)))
@MainActor
struct AlmaUXApprovalDraftStreamTests {
    private let transport = StubHTTPTransport()

    private struct Harness {
        let env: AppEnvironment
        let session: AccountSession
        let store: AppStore
        let scene: SceneSession
        let defaults: UserDefaults
        let rootDir: URL
    }

    private func withHarness(
        isNetworkSatisfied: @escaping @MainActor () -> Bool = { true },
        now: (@Sendable () -> Date)? = nil,
        _ body: @MainActor (Harness) async throws -> Void
    ) async throws {
        let suite = "io.happyclaw.alma.ux.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-alma-ux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let url = try #require(URL(string: "https://alma-ux.example.com"))
        let creds = ServerCredentials(serverURL: url.absoluteString, username: "alice", sessionToken: "tok.sig")
        let env = AppEnvironment(
            keychain: AlmaUXTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: rootDir,
            outboxRetryDelays: [],
            isNetworkSatisfied: isNetworkSatisfied,
            now: now ?? Date.init,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: url.absoluteString,
            username: creds.username
        )
        let store = session.store
        store.serverURLString = url.absoluteString
        store.activateIdentity(serverURL: url.absoluteString, username: creds.username)
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: creds.sessionToken)
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:main", name: "Main", folder: "main", workMode: "multi", isHome: true, isMyHome: true),
        ]
        store.sessionsByWorkspace["web:main"] = [
            SessionInfo(id: "s1", name: "会话 A", status: "idle", createdAt: "2026-12-26T01:00:00Z"),
            SessionInfo(id: "s2", name: "会话 B", status: "idle", createdAt: "2026-12-26T01:01:00Z"),
        ]
        let scene = env.makeSceneSession(isMainWindow: true)
        env.sceneRegistry.updatePhase(scene: scene.id, phase: .active, isMainWindow: true)
        await scene.selectSession(workspaceJid: "web:main", sessionId: "s1", loadContent: false)

        defer {
            store.cancelAllOutboxTasks()
            _ = env.closeCurrentSession(reason: .switchAccount)
            try? FileManager.default.removeItem(at: rootDir)
        }
        try await body(Harness(env: env, session: session, store: store, scene: scene, defaults: defaults, rootDir: rootDir))
    }

    nonisolated private static func makeV2ApprovalToken(
        workItemId: String,
        version: Int,
        accountHash: String,
        bindingId: String,
        deviceId: String,
        userId: String = "u-alma",
        keyGen: Int = 1,
        exp: Int64 = 1_900_000_000
    ) -> String {
        let claims: [String: Any] = [
            "accountHash": accountHash,
            "bindingId": bindingId,
            "deviceId": deviceId,
            "exp": exp,
            "keyGen": keyGen,
            "userId": userId,
            "v": 2,
            "ver": version,
            "workItemId": workItemId,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])) ?? Data()
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(b64).testsig"
    }

    private func bindV2DevicePolicy(
        on h: Harness,
        deviceId: String = "11111111-1111-4111-8111-111111111111",
        bindingId: String = "22222222-2222-4222-8222-222222222222"
    ) async throws -> (accountHash: String, bindingTag: String, bindingId: String, deviceId: String) {
        let normalized = ServerURLPolicy.normalize(h.session.serverURL)
        let userId = "u-alma"
        h.store.currentUser = UserPublic(id: userId, username: "alice", displayName: "Alice", role: "member")
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: userId)
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let futureLeaseMs = Int64(Date().timeIntervalSince1970 * 1_000) + 7 * 86_400_000

        let bindingStore = APNsBindingKeychainStore(
            service: "io.happyclaw.test.alma.\(UUID().uuidString)",
            backing: InMemoryKeychainSecItemBackingForAlma()
        )
        let existing = APNsPersistedBindingRecord(
            normalizedServerURL: normalized,
            deviceId: deviceId,
            deviceSecret: String(repeating: "a", count: 64),
            bindingEpoch: 1
        )
        try bindingStore.save(existing)

        let prevHandler = transport.responseHandler
        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/push/apns/status" {
                return almaUXJSONResponse(
                    url: req.url!,
                    body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#
                )
            }
            if path == "/api/push/apns/device-bind" {
                return almaUXJSONResponse(
                    url: req.url!,
                    body: """
                    {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":1,"policy":{"policy_revision":1,"privacy_epoch":1,"privacy_mode":"full","full_preview_lease_until_ms":\(futureLeaseMs),"global_hide_preview":false,"badge_enabled":true,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}}
                    """
                )
            }
            if path == "/api/push/apns/device-policy" {
                return almaUXJSONResponse(
                    url: req.url!,
                    body: """
                    {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":{"policy_revision":2,"privacy_epoch":1,"privacy_mode":"full","full_preview_lease_until_ms":\(futureLeaseMs),"global_hide_preview":false,"badge_enabled":true,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}}
                    """
                )
            }
            return almaUXJSONResponse(url: req.url!, body: #"{"success":true}"#)
        }
        let lockDefaults = try #require(TestDefaults.suite(named: "io.happyclaw.alma.policy.\(UUID().uuidString)"))
        let snapshotDir = h.rootDir
        let coordinator = APNsDevicePolicyCoordinator(
            session: h.session,
            bindingStore: bindingStore,
            appLock: AppLockCoordinator(userDefaults: lockDefaults),
            preferences: h.env.preferences,
            privacyGateCache: HCFleetLocalPrivacyGateCache(directory: snapshotDir),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: snapshotDir) },
            reloadWidgetTimelines: {}
        )
        h.session.devicePolicyCoordinator = coordinator
        await coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        transport.responseHandler = prevHandler
        #expect(coordinator.activationState == .registered)
        return (accountHash, bindingTag, bindingId, deviceId)
    }

    // MARK: - 1. Approval Notification Category, Parser & Routing (Alma 6d726b29 / RFC-0002 V2)

    @Test("Notification category registers HC_WORK_ITEM_APPROVAL_V2 with versioned V2 approve/stop actions and parses approvalToken")
    func notificationCategoryAndPayloadParsing() {
        let categories = HCWorkItemNotificationCategory.categories()
        #expect(categories.count == 1)
        let category = categories.first
        #expect(category?.identifier == HCWorkItemNotificationCategory.v2CategoryIdentifier)
        #expect(category?.actions.map(\.identifier) == [
            HCWorkItemNotificationCategory.v2ApproveActionIdentifier,
            HCWorkItemNotificationCategory.v2StopActionIdentifier,
        ])
        #expect(category?.actions.first?.options.contains(.authenticationRequired) == true)
        #expect(category?.actions.first?.options.contains(.destructive) == false)
        #expect(category?.actions.last?.options.contains(.authenticationRequired) == true)
        #expect(category?.actions.last?.options.contains(.destructive) == true)

        let token = Self.makeV2ApprovalToken(
            workItemId: "wi-101",
            version: 3,
            accountHash: "096ef27f70ecc78e",
            bindingId: "11111111-2222-4333-8444-555555555555",
            deviceId: "dev-1"
        )
        let approveReq = APNsPushCenter.parseWorkItemAction(
            actionIdentifier: HCWorkItemNotificationCategory.v2ApproveActionIdentifier,
            userInfo: [
                "workItemId": "wi-101",
                "workspaceJid": "web:main",
                "sessionId": "s1",
                "expectedVersion": 3,
                "approvalToken": token,
                "accountHash": "096ef27f70ecc78e",
                "bindingTag": "cf4c4732fd3b8f8a",
            ]
        )
        #expect(approveReq?.isVersionedV2 == true)
        #expect(approveReq?.hasCompleteV2Payload == true)
        #expect(approveReq?.expectedVersion == 3)
        #expect(approveReq?.approvalToken == token)
        #expect(approveReq?.parsedApprovalTokenClaims?.workItemId == "wi-101")

        // Legacy V1 action identifiers parse with `isVersionedV2 == false` so handler opens detail only.
        let legacyStopReq = APNsPushCenter.parseWorkItemAction(
            actionIdentifier: HCWorkItemNotificationCategory.stopActionIdentifier,
            userInfo: ["work_item_id": "wi-202", "workspace_jid": " web:snake ", "session_id": " s-snake "]
        )
        #expect(legacyStopReq?.workItemId == "wi-202")
        #expect(legacyStopReq?.kind == .stop)
        #expect(legacyStopReq?.isVersionedV2 == false)
        #expect(legacyStopReq?.hasCompleteV2Payload == false)

        // Unknown actions, missing workItemId, or whitespace-only workspaceJid return nil
        #expect(APNsPushCenter.parseWorkItemAction(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: ["workItemId": "wi-1"]) == nil)
        #expect(APNsPushCenter.parseWorkItemAction(actionIdentifier: HCWorkItemNotificationCategory.v2ApproveActionIdentifier, userInfo: [:]) == nil)
        #expect(APNsPushCenter.parseDeepLinkTarget(from: ["workspaceJid": "   "]) == nil)

        // Default tap with workItemId parses as a deep link target even without workspaceJid
        let deepLink = APNsPushCenter.parseDeepLinkTarget(from: ["work_item_id": "wi-303"])
        #expect(deepLink == PushDeepLinkTarget(workspaceJid: "", sessionId: nil, workItemId: "wi-303"))

        // Bundle guard keeps delegate configuration safe in hostless test runner
        let suite = "io.happyclaw.apns.cat.\(UUID().uuidString)"
        if let defaults = TestDefaults.suite(named: suite) {
            let center = APNsPushCenter(userDefaults: defaults)
            center.configureNotificationCenterDelegate()
        }
    }

    @Test("Interactive V2 work-item notification actions use /notification-action, legacy opens detail only, and 409/404/offline fall back to detail")
    func workItemNotificationActionRoutingAndFallbacks() async throws {
        let online = LockedBox<Bool>(true)
        let recordedPaths = LockedBox<[String]>([])
        try await withHarness(isNetworkSatisfied: { online.value }) { h in
            let bound = try await bindV2DevicePolicy(on: h)

            func makeV2Req(id: String, kind: PushWorkItemActionRequest.Kind, ver: Int = 2) -> PushWorkItemActionRequest {
                PushWorkItemActionRequest(
                    workItemId: id,
                    kind: kind,
                    isVersionedV2: true,
                    expectedVersion: ver,
                    approvalToken: Self.makeV2ApprovalToken(
                        workItemId: id,
                        version: ver,
                        accountHash: bound.accountHash,
                        bindingId: bound.bindingId,
                        deviceId: bound.deviceId
                    ),
                    accountHash: bound.accountHash,
                    bindingTag: bound.bindingTag
                )
            }

            // 0. Legacy V1 action opens detail ONLY with 0 REST mutations
            recordedPaths.value = []
            let legacyOutcome = await h.env.handlePushWorkItemAction(
                PushWorkItemActionRequest(workItemId: "wi-legacy", kind: .approve, isVersionedV2: false)
            )
            #expect(legacyOutcome == .fallbackToDetail(workItemId: "wi-legacy", reason: .legacyActionRequiresDetail))
            #expect(recordedPaths.value.isEmpty)
            #expect(h.scene.presentedWorkItemDetailID == "wi-legacy")
            h.scene.presentedWorkItemDetailID = nil

            // 1. Happy path: V2 Approve succeeds via `/api/work-items/:id/notification-action`
            transport.responseHandler = { req in
                recordedPaths.withLock { $0.append(req.url?.path ?? "") }
                return almaUXJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"item":{"id":"wi-1","title":"部署检查","status":"open","stage":"working","workspaceJid":"web:main","updatedAt":"2026-12-26T09:00:00Z"}}"#
                )
            }
            let approveOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-1", kind: .approve))
            #expect(approveOutcome == .succeeded(workItemId: "wi-1", approve: true))
            #expect(recordedPaths.value.last == "/api/work-items/wi-1/notification-action")
            #expect(h.session.workItemsStore.item(id: "wi-1")?.stage == "working")
            #expect(h.scene.presentedWorkItemDetailID == nil)

            // 2. Happy path: V2 Stop succeeds via `/api/work-items/:id/notification-action`
            transport.responseHandler = { req in
                recordedPaths.withLock { $0.append(req.url?.path ?? "") }
                return almaUXJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"item":{"id":"wi-2","title":"后台重构","status":"ended","stage":"stopped","workspaceJid":"web:main","updatedAt":"2026-12-26T09:01:00Z"}}"#
                )
            }
            let stopOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-2", kind: .stop))
            #expect(stopOutcome == .succeeded(workItemId: "wi-2", approve: false))
            #expect(recordedPaths.value.last == "/api/work-items/wi-2/notification-action")
            #expect(h.session.workItemsStore.item(id: "wi-2")?.stage == "stopped")

            // 2b. 409 version conflict falls back to detail without calling `/approve`
            transport.responseHandler = { req in
                recordedPaths.withLock { $0.append(req.url?.path ?? "") }
                return almaUXJSONResponse(url: req.url!, status: 409, body: #"{"code":"work_item_version_conflict","error":"stale version"}"#)
            }
            let conflictOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-409", kind: .approve))
            if case let .fallbackToDetail(id, reason) = conflictOutcome, case .versionConflict = reason {
                #expect(id == "wi-409")
            } else {
                Issue.record("Expected versionConflict fallback, got \(conflictOutcome)")
            }
            #expect(recordedPaths.value.last == "/api/work-items/wi-409/notification-action")
            #expect(h.scene.presentedWorkItemDetailID == "wi-409")
            h.scene.presentedWorkItemDetailID = nil

            // 2c. 404 server downgrade fails closed to detail (NEVER falls back to `/approve`)
            transport.responseHandler = { req in
                recordedPaths.withLock { $0.append(req.url?.path ?? "") }
                return almaUXJSONResponse(url: req.url!, status: 404, body: #"{"error":"not found"}"#)
            }
            let downgradeOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-404", kind: .approve))
            #expect(downgradeOutcome == .fallbackToDetail(workItemId: "wi-404", reason: .unsupportedByServer))
            #expect(!recordedPaths.value.contains("/api/work-items/wi-404/approve"))
            #expect(h.scene.presentedWorkItemDetailID == "wi-404")
            h.scene.presentedWorkItemDetailID = nil

            // 3. Offline fallback: never drops action — opens work item detail sheet
            online.value = false
            let offlineOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-offline", kind: .approve))
            #expect(offlineOutcome == .fallbackToDetail(workItemId: "wi-offline", reason: .offline))
            #expect(h.scene.presentedWorkItemDetailID == "wi-offline")
            h.scene.presentedWorkItemDetailID = nil

            // 4. Server error fallback: opens work item detail sheet instead of silently dropping
            online.value = true
            transport.responseHandler = { req in
                almaUXJSONResponse(url: req.url!, status: 500, body: #"{"error":"server busy"}"#)
            }
            let failedOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-err", kind: .approve))
            if case let .fallbackToDetail(id, reason) = failedOutcome, case .requestFailed = reason {
                #expect(id == "wi-err")
            } else {
                Issue.record("Expected requestFailed fallback, got \(failedOutcome)")
            }
            #expect(h.scene.presentedWorkItemDetailID == "wi-err")
            h.scene.presentedWorkItemDetailID = nil

            // 5. Mid-request session expiry preserves detail route on SceneRegistry and clears sheet on rebind
            h.scene.presentedWorkItemDetailID = "wi-stale"
            let envRef = h.env
            transport.responseHandler = { req in
                await MainActor.run {
                    _ = envRef.closeCurrentSession(reason: .expired, authError: "登录已失效")
                }
                return almaUXJSONResponse(url: req.url!, status: 401, body: #"{"error":"unauthorized"}"#)
            }
            let expiredOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-401", kind: .approve))
            #expect(expiredOutcome == .fallbackToDetail(workItemId: "wi-401", reason: .notSent))
            #expect(h.scene.presentedWorkItemDetailID == nil)
            #expect(h.env.sceneRegistry.pendingRoute(for: AccountSessionID(), allowSignedOutRoute: true) == .workItem(id: "wi-401"))

            // 6. Signed-out fallback: enqueues `.workItem(id:)` in SceneRegistry so it opens after sign-in
            let signedOutOutcome = await h.env.handlePushWorkItemAction(makeV2Req(id: "wi-signed-out", kind: .stop))
            #expect(signedOutOutcome == .fallbackToDetail(workItemId: "wi-signed-out", reason: .signedOut))
            let queued = h.env.sceneRegistry.pendingRoute(for: AccountSessionID(), allowSignedOutRoute: true)
            #expect(queued == .workItem(id: "wi-signed-out"))
        }
    }

    @Test("Work-item notification actions await cold-start restore and defer when App Lock is active")
    func workItemNotificationActionAppLockAndColdRestore() async throws {
        try await withHarness { h in
            let bound = try await bindV2DevicePolicy(on: h)
            func makeV2Req(id: String, kind: PushWorkItemActionRequest.Kind) -> PushWorkItemActionRequest {
                PushWorkItemActionRequest(
                    workItemId: id,
                    kind: kind,
                    isVersionedV2: true,
                    expectedVersion: 1,
                    approvalToken: Self.makeV2ApprovalToken(
                        workItemId: id,
                        version: 1,
                        accountHash: bound.accountHash,
                        bindingId: bound.bindingId,
                        deviceId: bound.deviceId
                    ),
                    accountHash: bound.accountHash,
                    bindingTag: bound.bindingTag
                )
            }

            // 1. App Lock active -> enqueues detail route without firing API
            let lockSuite = "io.happyclaw.alma.ux.lock.\(UUID().uuidString)"
            let lockDefaults = try #require(TestDefaults.suite(named: lockSuite))
            let lock = AppLockCoordinator(userDefaults: lockDefaults, authenticator: { _ in .succeeded })
            _ = await lock.setEnabled(true)
            lock.lockIfEnabled()
            let lockedOutcome = await h.env.handlePushWorkItemAction(
                makeV2Req(id: "wi-locked", kind: .approve),
                appLock: lock
            )
            #expect(lockedOutcome == .fallbackToDetail(workItemId: "wi-locked", reason: .appLocked))
            #expect(h.env.sceneRegistry.pendingRoute(for: h.session.id, allowSignedOutRoute: true) == .workItem(id: "wi-locked"))

            // 2. Cold-launch `.authenticating` -> awaits initialRestoreTask and succeeds once connected
            h.store.connectionState = .authenticating
            transport.responseHandler = { req in
                almaUXJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"item":{"id":"wi-cold","title":"冷启审批","status":"open","stage":"working","workspaceJid":"web:main","updatedAt":"2026-12-26T09:02:00Z"}}"#
                )
            }
            h.env.initialRestoreTask = Task { @MainActor in
                await Task.yield()
                h.store.connectionState = .connected(demo: false)
            }
            let unlockedSuite = "io.happyclaw.alma.ux.unlocked.\(UUID().uuidString)"
            let unlockedDefaults = try #require(TestDefaults.suite(named: unlockedSuite))
            let coldOutcome = await h.env.handlePushWorkItemAction(
                makeV2Req(id: "wi-cold", kind: .approve),
                appLock: AppLockCoordinator(userDefaults: unlockedDefaults)
            )
            #expect(coldOutcome == .succeeded(workItemId: "wi-cold", approve: true))

            // 3. Foreground `.inactive` (Long-Look notification pull-down) does NOT post redundant local notification,
            //    whereas true `.background` (no foreground scene) posts a local fallback notification.
            h.env.sceneRegistry.updatePhase(scene: h.scene.id, phase: .inactive, isMainWindow: true)
            var postedFallbackIDs: [String] = []
            transport.responseHandler = { req in
                almaUXJSONResponse(url: req.url!, status: 500, body: #"{"error":"unavailable"}"#)
            }
            _ = await h.env.handlePushWorkItemAction(
                makeV2Req(id: "wi-inactive-fail", kind: .approve),
                appLock: AppLockCoordinator(userDefaults: unlockedDefaults),
                postBackgroundFallbackNotification: { id, _, _ in postedFallbackIDs.append(id) }
            )
            #expect(postedFallbackIDs.isEmpty)

            h.env.sceneRegistry.updatePhase(scene: h.scene.id, phase: .background, isMainWindow: true)
            let bgOutcome = await h.env.handlePushWorkItemAction(
                makeV2Req(id: "wi-bg-fail", kind: .stop),
                appLock: AppLockCoordinator(userDefaults: unlockedDefaults),
                postBackgroundFallbackNotification: { id, _, _ in
                    postedFallbackIDs.append(id)
                }
            )
            if case let .fallbackToDetail(id, reason) = bgOutcome, case .requestFailed = reason {
                #expect(id == "wi-bg-fail")
            } else {
                Issue.record("Expected requestFailed fallback, got \(bgOutcome)")
            }
            #expect(postedFallbackIDs == ["wi-bg-fail"])

            // 4. Default push tap carrying `workItemId` opens the detail sheet directly
            h.env.sceneRegistry.updatePhase(scene: h.scene.id, phase: .active, isMainWindow: true)
            h.scene.presentedWorkItemDetailID = nil
            await h.env.handlePushDeepLink(PushDeepLinkTarget(workspaceJid: "", sessionId: nil, workItemId: "wi-303"))
            #expect(h.scene.presentedWorkItemDetailID == "wi-303")
            #expect(h.scene.escapeModalState.workItemDetail)
            #expect(h.scene.escapeModalState.anyPresented)
            h.scene.presentedWorkItemDetailID = nil

            // 5. Mid-request account switch drops Account A's work item instead of leaking it into Account B
            let envRef = h.env
            transport.responseHandler = { req in
                await MainActor.run {
                    _ = envRef.replaceSession(
                        reason: .switchAccount,
                        state: .live,
                        serverURL: "https://account-b.example.com",
                        username: "bob"
                    )
                }
                return almaUXJSONResponse(url: req.url!, status: 200, body: #"{"success":true,"item":{"id":"wi-account-a","title":"A","status":"open"}}"#)
            }
            let switchedOutcome = await h.env.handlePushWorkItemAction(
                makeV2Req(id: "wi-account-a", kind: .approve),
                appLock: AppLockCoordinator(userDefaults: unlockedDefaults)
            )
            #expect(switchedOutcome == .fallbackToDetail(workItemId: "wi-account-a", reason: .notSent))
            let accountBID = try #require(h.env.currentSession?.id)
            #expect(h.env.sceneRegistry.pendingRoute(for: accountBID, allowSignedOutRoute: true) == nil)
        }
    }

    // MARK: - 2. Failed/Cancelled Message Prepend Draft Recovery (Alma 5b210d40 / PM-560)

    @Test("Recovering a failed message after switching sessions writes back to the original session's persisted draft without touching the current session")
    func draftRecoveryAfterSwitchingSessions() async throws {
        try await withHarness { h in
            let keyA = SessionAddress.runtimeJid(workspaceJid: "web:main", sessionId: "s1")
            let keyB = SessionAddress.runtimeJid(workspaceJid: "web:main", sessionId: "s2")
            let quoteA = ChatMessage(
                id: "q-a", chatJid: keyA, sender: "assistant", senderName: "HappyClaw",
                content: "会话 A 的引用", timestamp: "2026-12-26T01:00:00Z", isFromMe: true
            )
            let photoA = OutgoingImageAttachment(id: "att-a", data: "QUFB", mimeType: "image/png", fileName: "a.png")

            // Send fails on session A -> sits in outbox
            transport.responseHandler = { req in
                almaUXJSONResponse(url: req.url!, status: 500, body: #"{"error":"upstream failed"}"#)
            }
            h.scene.composerText = "会话 A 未送达的消息"
            h.scene.composerAttachments = [photoA]
            h.scene.replyingToMessage = quoteA
            #expect(await h.scene.sendCurrentDraft() == false)
            let failedPending = try #require(h.store.pendingOutgoing.values.first)

            // User switches to session B and starts typing a completely unrelated draft
            await h.scene.selectSession(workspaceJid: "web:main", sessionId: "s2", loadContent: false)
            h.scene.composerText = "会话 B 正在输入"

            // Pull session A's failed message back to draft while viewing session B
            h.scene.editPendingMessage(failedPending.id)

            // Session B's composer is untouched
            #expect(h.scene.activeSessionKey == keyB)
            #expect(h.scene.composerText == "会话 B 正在输入")
            #expect(h.scene.composerAttachments.isEmpty)
            #expect(h.scene.replyingToMessage == nil)

            // Session A's persisted draft (in memory & UserDefaults) has the recovered text, attachment & quote
            let scopedA = h.store.draftKey(keyA)
            #expect(h.store.draftsBySessionKey[scopedA]?.text == "会话 A 未送达的消息")
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[scopedA]?.text == "会话 A 未送达的消息")
            #expect(h.scene.attachmentsBySessionKey[keyA]?.map(\.id) == ["att-a"])
            #expect(h.scene.replyingToMessageBySessionKey[keyA]?.id == "q-a")

            // Switching back to session A displays the recovered draft, attachment, and quote smoothly
            await h.scene.selectSession(workspaceJid: "web:main", sessionId: "s1", loadContent: false)
            #expect(h.scene.composerText == "会话 A 未送达的消息")
            #expect(h.scene.composerAttachments.map(\.id) == ["att-a"])
            #expect(h.scene.replyingToMessage?.id == "q-a")
        }
    }

    @Test("Recovering a failed message into the active session prepends ahead of newly typed text and stays idempotent on repeat")
    func draftRecoveryPrependsBeforeNewTextAndIsIdempotent() async throws {
        try await withHarness { h in
            let key = try #require(h.scene.activeSessionKey)
            let oldQuote = ChatMessage(
                id: "q-old", chatJid: key, sender: "assistant", senderName: "HappyClaw",
                content: "旧引用内容", timestamp: "2026-12-26T01:00:00Z", isFromMe: true
            )
            let newQuote = ChatMessage(
                id: "q-new", chatJid: key, sender: "assistant", senderName: "HappyClaw",
                content: "新引用内容", timestamp: "2026-12-26T01:01:00Z", isFromMe: true
            )
            let oldPhoto = OutgoingImageAttachment(id: "att-old", data: "QUFB")
            let newPhoto = OutgoingImageAttachment(id: "att-new", data: "QkJC")

            // Send fails on session A
            transport.responseHandler = { req in
                almaUXJSONResponse(url: req.url!, status: 500, body: #"{"error":"network reset"}"#)
            }
            h.scene.composerText = "第一条失败消息"
            h.scene.composerAttachments = [oldPhoto]
            h.scene.replyingToMessage = oldQuote
            #expect(await h.scene.sendCurrentDraft() == false)
            let failedPending = try #require(h.store.pendingOutgoing.values.first)

            // User starts typing a new message with a new attachment and a new quote
            h.scene.composerText = "第二条刚打的字"
            h.scene.composerAttachments = [newPhoto]
            h.scene.replyingToMessage = newQuote

            // Edit / recover the failed message
            h.scene.editPendingMessage(failedPending.id)

            // Failed text (with its quote preserved inline since a new quote is active) prepends in front of new text
            let expected = "> **助手**：旧引用内容\n\n第一条失败消息\n\n第二条刚打的字"
            #expect(h.scene.composerText == expected)
            #expect(h.scene.composerAttachments.map(\.id) == ["att-new", "att-old"])
            #expect(h.scene.replyingToMessage?.id == "q-new")
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[h.store.draftKey(key)]?.text == expected)

            // Repeated recovery of the same text is idempotent (no double stacking)
            h.scene.recoverUnsentMessageToDraft(
                sessionKey: key,
                text: "> **助手**：旧引用内容\n\n第一条失败消息",
                attachments: [oldPhoto]
            )
            #expect(h.scene.composerText == expected)
            #expect(h.scene.composerAttachments.map(\.id) == ["att-new", "att-old"])

            // Clearing the scene quote and recovering another message never resurrects a zombie quote from AppStore
            h.scene.replyingToMessage = nil
            h.scene.composerText = ""
            h.scene.composerAttachments = []
            h.scene.recoverUnsentMessageToDraft(sessionKey: key, text: "无引用后续消息")
            #expect(h.scene.replyingToMessage == nil)
            #expect(h.scene.composerText == "无引用后续消息")

            // Signed-out scene & closed store must never persist stale account's draft to UserDefaults
            let oldStore = h.store
            let oldScopedKey = oldStore.draftKey(key)
            oldStore.deleteDraft(for: key)
            oldStore.saveLocalDrafts()
            _ = h.env.closeCurrentSession(reason: .signOut())
            #expect(h.scene.accountSession == nil)
            ComposerDraftRecoveryCoordinator.recoverMessageToTargetDraft(
                store: oldStore,
                originScene: h.scene,
                sessionKey: key,
                draftText: "旧账号残留",
                content: "旧账号残留"
            )
            #expect(h.scene.composerText.isEmpty)
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[oldScopedKey] == nil)
        }
    }

    @Test("Staging failure after switching sessions preserves pasted blocks without duplicating them into draftText")
    func stagingFailureWithPastedBlocksAvoidsDuplication() async throws {
        try await withHarness { h in
            let keyA = try #require(h.scene.activeSessionKey)
            let dir = try #require(h.store.outboxDirectory)
            // Block outbox manifest persistence so `enqueueOutgoing` fails before `onPersisted`.
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)

            // 1. Async attachment staging fails AFTER the user switches from session A to session B:
            //    pasted block stays in `pastedBlocksBySessionKey[keyA]` and is NOT duplicated inline into `draftText`.
            let chip = HCPastedTextBlock(text: String(repeating: "P", count: 3_500))
            let photo = OutgoingImageAttachment(id: "att-stage-fail", data: "QUFB")
            h.scene.composerText = "附带粘贴块"
            h.scene.composerPastedBlocks = [chip]
            h.scene.composerAttachments = [photo]
            h.store.saveLocalDrafts()

            let sceneRef = h.scene
            h.store.sharedData.stageOutboxAttachments = { _, _, _ in
                await MainActor.run {
                    sceneRef.selectedSessionId = "s2"
                }
                throw NSError(domain: "StagingTest", code: 1)
            }
            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.scene.selectedSessionId == "s2")
            #expect(h.store.draftsBySessionKey[h.store.draftKey(keyA)]?.text == "附带粘贴块")
            #expect(h.scene.pastedBlocksBySessionKey[keyA] == [chip])

            // 2. Override-text staging failure prepends the failed override prompt into the target session's draft.
            h.scene.selectedSessionId = "s1"
            h.scene.composerAttachments = []
            h.scene.composerPastedBlocks = []
            h.scene.composerText = "已有新草稿"
            h.store.saveLocalDrafts()
            #expect(await h.scene.sendCurrentDraft(overrideText: "快捷发送失败文案") == false)
            #expect(h.store.draftsBySessionKey[h.store.draftKey(keyA)]?.text == "快捷发送失败文案\n\n已有新草稿")
        }
    }

    // MARK: - 3. Composer Measurement Cache, Stream Tail Stability & Scroll Selection Gate

    @Test("Composer text measurement uses bounded (textHash, utf8Count, width, fontKey) LRU cache across widths and guards NaN widths")
    func composerMeasurementBoundedWidthCache() {
        var cache = HCComposerTextMeasurement(capacity: 4)
        let draft = "多宽度测试草稿，验证键盘动画期间复用测高结果"

        // Sweeping across 4 distinct widths caches each width once
        let widths: [CGFloat] = [300, 320, 340, 360]
        for w in widths {
            let h = cache.resolvedHeight(text: draft, width: w, lineHeight: 20, minHeight: 44, lineLimit: 6, font: "SF", pointSize: 17) {
                w == 300 ? 64 : 44
            }
            #expect(h.height == (w == 300 ? 64 : 44))
        }
        #expect(cache.measureCount == 4)
        #expect(cache.cachedCount == 4)

        // Re-querying all 4 widths hits cache with zero additional TextKit measurements
        for w in widths {
            let h = cache.resolvedHeight(text: draft, width: w, lineHeight: 20, minHeight: 44, lineLimit: 6, font: "SF", pointSize: 17) {
                Issue.record("Expected cache hit for width \(w)")
                return 999
            }
            #expect(h.height == (w == 300 ? 64 : 44))
        }
        #expect(cache.measureCount == 4)
        #expect(cache.cacheHitCount == 4)

        // Key fields reflect deterministic textHash, utf8Count, width, and fontKey
        let k1 = HCComposerTextMeasurement.Key(width: 300, text: draft, lineHeight: 20, font: "SF", pointSize: 17)
        let k2 = HCComposerTextMeasurement.Key(width: 300, text: draft, lineHeight: 20, font: "SF", pointSize: 17)
        let kDiffFont = HCComposerTextMeasurement.Key(width: 300, text: draft, lineHeight: 20, font: "Serif", pointSize: 17)
        #expect(k1 == k2)
        #expect(k1.utf8Count == draft.utf8.count)
        #expect(k1.textHash == k2.textHash)
        #expect(k1.fontKey != kDiffFont.fontKey)

        // Promote width 300 to MRU, then insert 5th width 380 -> width 320 (LRU) is evicted, NOT 300
        _ = cache.resolvedHeight(text: draft, width: 300, lineHeight: 20, minHeight: 44, lineLimit: 6, font: "SF", pointSize: 17) {
            Issue.record("Expected LRU promotion hit for width 300")
            return 999
        }
        _ = cache.resolvedHeight(text: draft, width: 380, lineHeight: 20, minHeight: 44, lineLimit: 6, font: "SF", pointSize: 17) { 44 }
        #expect(cache.cachedCount == 4)
        #expect(cache.measureCount == 5)
        // Width 300 must still hit (was promoted to MRU)
        _ = cache.resolvedHeight(text: draft, width: 300, lineHeight: 20, minHeight: 44, lineLimit: 6, font: "SF", pointSize: 17) {
            Issue.record("Width 300 should remain cached after LRU promotion")
            return 999
        }
        #expect(cache.measureCount == 5)
        // Width 320 was evicted and must re-measure
        _ = cache.resolvedHeight(text: draft, width: 320, lineHeight: 20, minHeight: 44, lineLimit: 6, font: "SF", pointSize: 17) { 44 }
        #expect(cache.measureCount == 6)

        // Non-finite (NaN) width never leaks into cache storage, and sub-0.5pt positive widths clamp to 0.5
        let nanKey = HCComposerTextMeasurement.Key(width: .nan, text: draft, lineHeight: 20)
        _ = cache.fittingHeight(for: nanKey) { 44 }
        #expect(cache.cachedCount == 4)
        #expect(HCComposerTextMeasurement.quantizedWidth(0.25) == 0.5)
    }

    @Test("ChatStreamTailRoom absorbs live-turn-end shrink, skips short threads, and releases only safely past reserved room")
    func streamTailRoomAbsorbsShrinkAndYieldsCleanly() {
        var room = ChatStreamTailRoom()

        // Short thread (content <= boundsHeight) already clamped at minOffsetY -> reserves 0pt
        #expect(room.absorbLiveTurnEndShrink(isFollowing: true, contentHeightBefore: 300, contentHeightAfter: 260, boundsHeight: 600, insetTop: 0) == 0)

        // Scrollable thread: live turn ends while following bottom and shrinks from 900pt to 864pt (-36pt)
        let reserved = room.absorbLiveTurnEndShrink(isFollowing: true, contentHeightBefore: 900, contentHeightAfter: 864, boundsHeight: 600, insetTop: 0)
        #expect(reserved == 36)
        // maxOffsetY stays identical (864 + 36 == 900 -> 0pt downward drop)
        let beforeGeo = ChatCollectionGeometry(contentOffsetY: 300, contentHeight: 900, boundsHeight: 600, insetTop: 0, insetBottom: 0)
        let afterGeo = ChatCollectionGeometry(contentOffsetY: 300, contentHeight: 864, boundsHeight: 600, insetTop: 0, insetBottom: reserved)
        #expect(beforeGeo.maxOffsetY == afterGeo.maxOffsetY)

        // Exact boundary (36 + 14 = 50pt) must NOT release (dropping 36pt would leave 14pt <= followReArmThreshold and re-arm follow)
        #expect(room.releaseIfScrolledAway(isFollowing: false, isUserDraggingOrDecelerating: false, distanceFromBottom: 36 + HCChatScrollPolicy.followReArmThreshold) == 36)

        // New content grows by 20pt -> reserved room shrinks to 16pt smoothly
        #expect(room.consumeGrowth(from: 864, to: 884) == 16)
        // Mid-drag or distance <= reserved + followReArmThreshold (16 + 14 = 30) keeps room to avoid overscroll snap
        #expect(room.releaseIfScrolledAway(isFollowing: false, isUserDraggingOrDecelerating: true, distanceFromBottom: 80) == 16)
        #expect(room.releaseIfScrolledAway(isFollowing: false, isUserDraggingOrDecelerating: false, distanceFromBottom: 30) == 16)
        // Idle and strictly past reserved + followReArmThreshold + epsilon releases cleanly
        #expect(room.releaseIfScrolledAway(isFollowing: false, isUserDraggingOrDecelerating: false, distanceFromBottom: 40) == 0)

        // Very large shrink is bounded by maxReservedInset (64pt)
        #expect(room.absorbLiveTurnEndShrink(isFollowing: true, contentHeightBefore: 1000, contentHeightAfter: 800, boundsHeight: 600, insetTop: 0) == ChatStreamTailRoom.maxReservedInset)
        room.reset()
        #expect(room.reservedBottomInset == 0)
    }

    @Test("ChatStreamTailRoom multi-pass settle reconciles against pre-apply baseline without overshoot inflation or double-counted rebound")
    func streamTailRoomMultiPassSettleReconcilesFromBaseline() {
        // 1. Estimate overshoot: 2000 -> pass 0 lays out at 2120 -> pass 1 self-sizes to 2010 (net +10pt).
        // Must reserve 0pt instead of treating the 110pt estimate correction as a live-turn contraction.
        let baseline = ChatStreamTailRoom()
        var room = baseline
        #expect(room.reconcileLiveTurnEnd(from: baseline, isFollowing: true, contentHeightBefore: 2000, contentHeightAfter: 2120, boundsHeight: 600, insetTop: 0) == 0)
        #expect(room.reconcileLiveTurnEnd(from: baseline, isFollowing: true, contentHeightBefore: 2000, contentHeightAfter: 2010, boundsHeight: 600, insetTop: 0) == 0)

        // 2. Shrink-then-rebound: 2000 -> pass 0 measures 1960 (-40pt) -> pass 1 settles at 1980 (net -20pt).
        // Must land at exactly 20pt (never double-counted to 0pt).
        #expect(room.reconcileLiveTurnEnd(from: baseline, isFollowing: true, contentHeightBefore: 2000, contentHeightAfter: 1960, boundsHeight: 600, insetTop: 0) == 40)
        #expect(room.reconcileLiveTurnEnd(from: baseline, isFollowing: true, contentHeightBefore: 2000, contentHeightAfter: 1980, boundsHeight: 600, insetTop: 0) == 20)

        // 3. Fresh session switch leaving a streaming session must NOT absorb live-turn-end shrink.
        #expect(!ChatStreamTailRoom.shouldAbsorbLiveTurnEnd(isStructuralChange: true, isFresh: true, hadLiveTurn: true, hasLiveTurn: false))
        #expect(ChatStreamTailRoom.shouldAbsorbLiveTurnEnd(isStructuralChange: true, isFresh: false, hadLiveTurn: true, hasLiveTurn: false))
    }

    @Test("ChatScrollSelectionGate disables user-bubble text selection while scrolling and resets on idle, session switch, and background")
    func scrollSelectionGateTogglesOnScrollPhase() {
        let controller = ChatScrollController()
        #expect(controller.selectionGate.isScrolling == false)
        #expect(ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: controller.selectionGate.isScrolling))

        controller.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        #expect(controller.selectionGate.isScrolling == true)
        #expect(!ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: controller.selectionGate.isScrolling))

        controller.handle(.scrollPhaseChanged(old: .interacting, new: .decelerating))
        #expect(controller.selectionGate.isScrolling == true)

        // Switching sessions mid-scroll resets selectionGate immediately (never stuck disabled)
        controller.resetForSession("web:main#agent:s2")
        #expect(controller.selectionGate.isScrolling == false)

        // Entering background mid-scroll also resets selectionGate
        controller.handle(.scrollPhaseChanged(old: .idle, new: .interacting))
        #expect(controller.selectionGate.isScrolling == true)
        controller.handle(.sceneEnteredBackground)
        #expect(controller.selectionGate.isScrolling == false)

        controller.handle(.scrollPhaseChanged(old: .idle, new: .decelerating))
        controller.handle(.scrollPhaseChanged(old: .decelerating, new: .idle))
        #expect(controller.selectionGate.isScrolling == false)
        #expect(ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: controller.selectionGate.isScrolling))
    }
}
