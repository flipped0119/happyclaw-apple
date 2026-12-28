import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class Stage2GlueKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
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

private final class Stage2GlueCredStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    private var loadStatus: OSStatus

    init(stored: ServerCredentials? = nil, loadStatus: OSStatus = errSecSuccess) {
        self.stored = stored
        self.loadStatus = loadStatus
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials; loadStatus = errSecSuccess }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult {
        lock.withLock {
            if loadStatus != errSecSuccess && loadStatus != errSecItemNotFound {
                return .unavailable(loadStatus)
            }
            if let stored { return .found(stored) }
            return .absent
        }
    }

    func load(authenticationContext: AnyObject?) -> ServerCredentials? {
        readCredentials(authenticationContext: authenticationContext).credentials
    }

    func loadUnprotected() -> ServerCredentials? {
        load()
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

@MainActor
private final class Stage2SpyLiveActivityHook: AccountSessionFleetFrameConsuming {
    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot = .unavailable
    var startAndReconcileCalls = 0
    var prepareForCloseReasons: [AccountCloseReason] = []
    var stopReasons: [AccountCloseReason] = []
    var fleetSignals: [String] = []

    func startAndReconcile() async { startAndReconcileCalls += 1 }
    func handleFleetSignal(reason: String) async { fleetSignals.append(reason) }
    func handlePolicyOrPreferenceChange() async {}
    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async {}
    func prepareForClose(reason: AccountCloseReason) { prepareForCloseReasons.append(reason) }
    func stop(reason: AccountCloseReason) async { stopReasons.append(reason) }
}

private final class Stage2DummyEventConnection: EventTransportConnection, @unchecked Sendable {
    func open() async throws {}
    func receive() async throws -> EventTransportFrame { throw CancellationError() }
    func close() {}
}

@MainActor
private func stage2Settle(maxYields: Int = 120, until condition: () -> Bool) async {
    for _ in 0..<maxYields {
        if condition() { return }
        await Task.yield()
    }
}

private func stage2PolicyJSON(rev: Int, epoch: Int, mode: String, leaseUntilMs: Int64, badge: Bool = false) -> String {
    """
    {"policy_revision":\(rev),"privacy_epoch":\(epoch),"privacy_mode":"\(mode)","full_preview_lease_until_ms":\(leaseUntilMs),"global_hide_preview":false,"badge_enabled":\(badge),"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}
    """
}

private func stage2Response(_ req: URLRequest, status: Int = 200, body: String) -> (Data, HTTPURLResponse) {
    StubHTTPTransport.response(for: req, status: status, body: body)
}

@Suite("RFC-0002 Stage 2 Glue — AppEnvironment Wiring, Teardown & Silent Push", .serialized)
@MainActor
struct RFC0002Stage2GlueIntegrationTests {
    @Test("Interactive login activates five-state device policy, injects LiveActivityCoordinator, isolates per-session DeviceBoundEventTransport, and orders sign-out teardown before logout")
    func interactiveLoginTransportIsolationAndSignOutTeardownOrder() async throws {
        let suite = "io.happyclaw.stage2.login.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-s2-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let eventsLog = LockedBox<[String]>([])
        let bindingIdA = "11111111-2222-4333-8444-555555555555"
        let bindingTagA = APNsIdentityHashing.bindingTag(for: bindingIdA)
        let bindingIdB = "22222222-3333-4444-8555-666666666666"
        let bindingTagB = APNsIdentityHashing.bindingTag(for: bindingIdB)
        let bindCounter = LockedBox<Int>(0)

        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            eventsLog.withLock { $0.append("\(method) \(path)") }
            switch (method, path) {
            case ("GET", "/api/push/apns/status"):
                return stage2Response(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                let idx = bindCounter.withLock { $0 += 1; return $0 }
                let bid = idx == 1 ? bindingIdA : bindingIdB
                let btag = idx == 1 ? bindingTagA : bindingTagB
                return stage2Response(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bid)","binding_tag":"\(btag)","binding_epoch":\(idx),"server_generation":1,"binding_token_revision":0,"policy":\(stage2PolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseUntilMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                let current = bindCounter.withLock { $0 }
                let bid = current == 1 ? bindingIdA : bindingIdB
                return stage2Response(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bid)","policy":\(stage2PolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            case ("DELETE", "/api/push/apns/live-activity/token"):
                return stage2Response(req, body: #"{"success":true,"removed":1,"binding_token_revision":1}"#)
            case ("POST", "/api/auth/logout"):
                return stage2Response(req, body: #"{"ok":true}"#)
            case ("GET", "/api/groups"):
                return stage2Response(req, body: #"{"groups":{}}"#)
            case ("GET", "/api/sessions"):
                return stage2Response(req, body: #"{"sessions":[]}"#)
            case ("GET", "/api/inbox/questions"):
                return stage2Response(req, body: #"{"questions":[]}"#)
            case ("GET", "/api/work-items"):
                return stage2Response(req, body: #"{"items":[]}"#)
            case ("GET", "/api/tasks"):
                return stage2Response(req, body: #"{"tasks":[]}"#)
            default:
                return stage2Response(req, body: "{}")
            }
        }

        let backing = Stage2GlueKeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let lock = AppLockCoordinator(userDefaults: defaults)
        let capturedHooks = LockedBox<[Stage2SpyLiveActivityHook]>([])

        let env = AppEnvironment(
            keychain: Stage2GlueCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in Stage2DummyEventConnection() },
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
            coordinatorFactory: { _, _ in
                let spy = Stage2SpyLiveActivityHook()
                capturedHooks.withLock { $0.append(spy) }
                return spy
            }
        )

        let url = try #require(URL(string: "https://glue.example.com"))
        let userA = UserPublic(id: "u-a", username: "alice", role: "admin")
        let clientA = HappyClawAPIClient(baseURL: url, sessionToken: "tok-a", transport: transport)
        let committedA = try await env.commitAuthenticatedSession(client: clientA, url: url, user: userA, token: "tok-a")
        #expect(committedA)
        let sessionA = try #require(env.currentSession)
        let policyA = try #require(sessionA.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        let spyA = try #require(sessionA.liveActivityCoordinator as? Stage2SpyLiveActivityHook)

        await stage2Settle { policyA.activationState == HCDevicePolicyActivationState.registered && spyA.startAndReconcileCalls == 1 }
        #expect(policyA.activationState == HCDevicePolicyActivationState.registered)
        #expect(spyA.startAndReconcileCalls == 1)

        // Session A's DeviceBoundEventTransport attaches bindingIdA on matching origin.
        let transportA = try #require(sessionA.transports.events as? DeviceBoundEventTransport)
        let wsReq = URLRequest(url: try #require(URL(string: "wss://glue.example.com/ws")))
        let decoratedA = transportA.decoratedRequest(for: wsReq)
        #expect(decoratedA.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader) == bindingIdA)

        // Sign in as Account B on the same origin: Session A closes and its transport generation is invalidated.
        let userB = UserPublic(id: "u-b", username: "bob", role: "admin")
        let clientB = HappyClawAPIClient(baseURL: url, sessionToken: "tok-b", transport: transport)
        let committedB = try await env.commitAuthenticatedSession(client: clientB, url: url, user: userB, token: "tok-b")
        #expect(committedB)
        let sessionB = try #require(env.currentSession)
        let policyB = try #require(sessionB.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await stage2Settle { policyB.activationState == HCDevicePolicyActivationState.registered }

        // Session A's old transport MUST strip credentials even on the exact same origin while Session B attaches bindingIdB!
        let staleDecoratedA = transportA.decoratedRequest(for: wsReq)
        #expect(staleDecoratedA.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader) == nil)
        #expect(staleDecoratedA.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceSecretHeader) == nil)
        let transportB = try #require(sessionB.transports.events as? DeviceBoundEventTransport)
        let decoratedB = transportB.decoratedRequest(for: wsReq)
        #expect(decoratedB.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader) == bindingIdB)

        // Verify Session A's teardown ran prepareForClose, stop, DELETE /live-activity/token BEFORE POST /api/auth/logout.
        #expect(spyA.prepareForCloseReasons == [AccountCloseReason.switchAccount])
        #expect(spyA.stopReasons == [AccountCloseReason.switchAccount])
        let logSnapshot = eventsLog.withLock { $0 }
        let deleteIdx = try #require(logSnapshot.firstIndex(of: "DELETE /api/push/apns/live-activity/token"))
        let logoutIdx = try #require(logSnapshot.firstIndex(of: "POST /api/auth/logout"))
        #expect(deleteIdx < logoutIdx)

        let closeTask = env.closeCurrentSession(reason: .signOut())
        await closeTask?.value
    }

    @Test("Cold recovery .restoring -> .live reuses persisted Keychain binding_epoch without bumping")
    func coldRecoveryReusesBindingEpoch() async throws {
        let suite = "io.happyclaw.stage2.cold.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-s2-cold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let serverURL = "https://cold.example.com"
        let normalized = ServerURLPolicy.normalize(serverURL)
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: normalized, userId: "u-cold")
        let bindingId = "33333333-4444-4555-8666-777777777777"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)

        let backing = Stage2GlueKeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        var existingRecord = APNsPersistedBindingRecord(normalizedServerURL: normalized)
        existingRecord.bindingEpoch = 7
        existingRecord.userId = "u-cold"
        existingRecord.accountHash = accountHash
        existingRecord.bindingId = bindingId
        existingRecord.bindingTag = bindingTag
        existingRecord.serverGeneration = 2
        existingRecord.confirmedPolicySummary = ConfirmedDevicePolicy(
            policyRevision: 3, privacyEpoch: 2, privacyMode: .full,
            fullPreviewLeaseUntilMs: leaseUntilMs, globalHidePreview: false,
            badgeEnabled: false, timeSensitiveEnabled: false,
            liveActivityEnabled: true, supportsVersionedWorkItemActions: true
        )
        try bindingStore.save(existingRecord)

        let seenBindEpochs = LockedBox<[Int]>([])
        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            switch (method, path) {
            case ("GET", "/api/auth/me"):
                return stage2Response(req, body: #"{"user":{"id":"u-cold","username":"colduser","role":"admin","status":"active"}}"#)
            case ("GET", "/api/push/apns/status"):
                return stage2Response(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let epoch = json["binding_epoch"] as? Int {
                    seenBindEpochs.withLock { $0.append(epoch) }
                }
                return stage2Response(req, body: """
                {"success":true,"reused":true,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":7,"server_generation":2,"binding_token_revision":4,"policy":\(stage2PolicyJSON(rev: 3, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            case ("GET", "/api/groups"):
                return stage2Response(req, body: #"{"groups":{}}"#)
            case ("GET", "/api/sessions"):
                return stage2Response(req, body: #"{"sessions":[]}"#)
            default:
                return stage2Response(req, body: "{}")
            }
        }

        let credStore = Stage2GlueCredStore(stored: ServerCredentials(serverURL: serverURL, username: "colduser", sessionToken: "tok-cold"))
        let lock = AppLockCoordinator(userDefaults: defaults)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let nowMs = Int64(nowDate.timeIntervalSince1970 * 1_000)
        try gateCache.write(
            HCFleetLocalPrivacyGate(
                accountHash: accountHash, bindingTag: bindingTag, privacyGeneration: 1,
                minAllowedPrivacyEpoch: 1, redacted: false, allowedFleetInstanceIds: [],
                revokedFleetInstanceIds: [], leaseExpiresAtMs: nowMs + 900_000, updatedAtMs: nowMs
            ),
            to: dir
        )
        let snapshotStore = HCSystemSnapshotStore(directory: dir)

        let env = AppEnvironment(
            keychain: credStore,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in Stage2DummyEventConnection() },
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
            coordinatorFactory: { _, _ in Stage2SpyLiveActivityHook() }
        )

        let restoreTask = try #require(env.restoreSavedAccountSession())
        await restoreTask.value
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        let spy = try #require(session.liveActivityCoordinator as? Stage2SpyLiveActivityHook)

        await stage2Settle { policy.activationState == HCDevicePolicyActivationState.registered && spy.startAndReconcileCalls == 1 }
        #expect(session.state == AccountSessionState.live)
        #expect(seenBindEpochs.withLock { $0 } == [7])
        #expect(policy.activationState == HCDevicePolicyActivationState.registered)
        #expect(spy.startAndReconcileCalls == 1)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("HCSilentPushSignal parsing rejects malformed payloads and handleSilentPushSignal commits syncRev only after fetch + disk write succeed")
    func silentPushSignalParsingDedupAndCommitContract() async throws {
        // Parsing checks
        #expect(HCSilentPushSignal.parse(userInfo: [
            "aps": ["content-available": 1],
            "hcBackgroundSync": "widgets",
            "accountHash": "096EF27F70ECC78E",
            "syncRev": 42,
        ]) == HCSilentPushSignal(kind: "widgets", accountHash: "096ef27f70ecc78e", syncRev: 42))
        #expect(HCSilentPushSignal.parse(userInfo: [
            "hcBackgroundSync": "widgets",
            "accountHash": "096ef27f70ecc78e",
            "syncRev": "99",
        ]) == HCSilentPushSignal(kind: "widgets", accountHash: "096ef27f70ecc78e", syncRev: 99))
        // Reject boolean syncRev, negative syncRev, content-available: 0, missing fields
        #expect(HCSilentPushSignal.parse(userInfo: [
            "hcBackgroundSync": "widgets",
            "accountHash": "096ef27f70ecc78e",
            "syncRev": NSNumber(value: true),
        ]) == nil)
        #expect(HCSilentPushSignal.parse(userInfo: [
            "hcBackgroundSync": "widgets",
            "accountHash": "096ef27f70ecc78e",
            "syncRev": -1,
        ]) == nil)
        #expect(HCSilentPushSignal.parse(userInfo: [
            "aps": ["content-available": 0],
            "hcBackgroundSync": "widgets",
            "accountHash": "096ef27f70ecc78e",
            "syncRev": 1,
        ]) == nil)

        let suite = "io.happyclaw.stage2.silent.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-s2-silent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let groupFetchCount = LockedBox<Int>(0)
        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/api/groups":
                groupFetchCount.withLock { $0 += 1 }
                return stage2Response(req, body: #"{"groups":{}}"#)
            case "/api/sessions":
                return stage2Response(req, body: #"{"sessions":[]}"#)
            case "/api/inbox/pending-questions":
                return stage2Response(req, body: #"{"questions":[]}"#)
            case "/api/automations":
                return stage2Response(req, body: #"{"automations":[]}"#)
            case "/api/work-items":
                return stage2Response(req, body: #"{"items":[]}"#)
            case "/api/tasks":
                return stage2Response(req, body: #"{"tasks":[]}"#)
            case "/api/status/active-runs":
                return stage2Response(req, body: #"{"runs":[]}"#)
            default:
                return stage2Response(req, body: "{}")
            }
        }

        let env = AppEnvironment(
            keychain: Stage2GlueCredStore(),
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

        let url = try #require(URL(string: "https://example.com"))
        let user = UserPublic(id: "u42", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)

        let expectedHash = APNsIdentityHashing.accountHash(normalizedServerURL: "https://example.com", userId: "u42")
        #expect(expectedHash == "096ef27f70ecc78e")
        let fetchesAfterSignIn = groupFetchCount.withLock { $0 }

        // 1. Mismatched accountHash -> .noData, 0 fetches, no syncRev commit
        let mismatch = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: "deadbeef00000000", syncRev: 10),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) }
        )
        #expect(mismatch == .noData)
        #expect(groupFetchCount.withLock { $0 } == fetchesAfterSignIn)
        #expect(env.lastCommittedSilentPushSyncRev(for: "deadbeef00000000") == nil)

        // 2. Disk write failure (nil snapshot store) -> .failed, syncRev NOT committed
        let writeFailed = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: expectedHash, syncRev: 10),
            snapshotStoreProvider: { nil as HCSystemSnapshotStore? }
        )
        #expect(writeFailed == .failed)
        #expect(env.lastCommittedSilentPushSyncRev(for: expectedHash) == nil)

        // 3. Successful fetch + disk write -> .newData and commits syncRev == 10
        let reloadedKinds = LockedBox<Set<String>>([])
        let succeeded = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: expectedHash, syncRev: 10),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) },
            reloadWidgetKinds: { kinds in reloadedKinds.withLock { $0.formUnion(kinds) } }
        )
        #expect(succeeded == .newData)
        #expect(env.lastCommittedSilentPushSyncRev(for: expectedHash) == 10)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("system-snapshot.json").path))

        // 4. Duplicate / stale syncRev <= 10 -> .noData with 0 additional fetches
        let fetchesBeforeDup = groupFetchCount.withLock { $0 }
        let duplicate = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: expectedHash, syncRev: 10),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) }
        )
        #expect(duplicate == .noData)
        #expect(groupFetchCount.withLock { $0 } == fetchesBeforeDup)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("Silent push defers safely when Keychain protected data is unavailable before first unlock")
    func silentPushDefersWhenProtectedDataUnavailable() async throws {
        let suite = "io.happyclaw.stage2.protected.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-s2-prot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = AppEnvironment(
            keychain: Stage2GlueCredStore(stored: nil, loadStatus: errSecInteractionNotAllowed),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: StubHTTPTransport { req in stage2Response(req, body: "{}") },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let outcome = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: "096ef27f70ecc78e", syncRev: 5),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) }
        )
        #expect(outcome == .noData)
        #expect(env.awaitingProtectedData)
        #expect(env.lastCommittedSilentPushSyncRev(for: "096ef27f70ecc78e") == nil)
    }

    @Test("makeSessionBoundTransports wraps URLSessionHTTPTransport with authorizedBaseURL and skips ephemeral Demo sessions")
    func transportWrappingForPersistentVsDemo() throws {
        let suite = "io.happyclaw.stage2.transport.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let env = AppEnvironment(
            keychain: Stage2GlueCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let bound = env.makeSessionBoundTransports(
            base: env.transports,
            serverURL: "https://app.example.com/subpath/"
        )
        #expect(bound.generation != nil)
        let http = try #require(bound.transports.http as? URLSessionHTTPTransport)
        #expect(http.authorizedBaseURL?.absoluteString == "https://app.example.com/subpath")
        let probeReq = URLRequest(url: try #require(URL(string: "https://app.example.com/subpath/api/groups")))
        let d1 = try #require(http.makeRedirectDelegate(for: probeReq))
        let d2 = try #require(http.makeRedirectDelegate(for: probeReq))
        #expect(d1 !== d2)
        let events = try #require(bound.transports.events as? DeviceBoundEventTransport)
        #expect(events.expectedSessionGeneration == bound.generation)
        #expect(events.authorizedBaseURL.absoluteString == "https://app.example.com/subpath")

        // Demo / ephemeral sessions must not be wrapped or mounted with APNs coordinators.
        let demoSession = env.enterDemoSession(hub: DemoHub(configuration: .standard))
        #expect(demoSession.isEphemeral)
        #expect(demoSession.devicePolicyCoordinator == nil)
        #expect(demoSession.liveActivityCoordinator == nil)
        #expect(!(demoSession.transports.events is DeviceBoundEventTransport))
    }
}
