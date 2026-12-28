import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class LATestKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private func key(_ q: [String: Any]) -> String { "\(q[kSecAttrService as String] as? String ?? "")|\(q[kSecAttrAccount as String] as? String ?? "")" }
    func add(_ query: [String: Any]) -> OSStatus {
        guard let data = query[kSecValueData as String] as? Data else { return errSecParam }
        let k = key(query)
        return lock.withLock { if storage[k] != nil { return errSecDuplicateItem }; storage[k] = data; return errSecSuccess }
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        let k = key(query)
        return lock.withLock { guard storage[k] != nil else { return errSecItemNotFound }; storage[k] = data; return errSecSuccess }
    }
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        let k = key(query)
        return lock.withLock { guard let data = storage[k] else { return (errSecItemNotFound, nil) }; return (errSecSuccess, data as AnyObject) }
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        let k = key(query); return lock.withLock { storage.removeValue(forKey: k); return errSecSuccess }
    }
    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) { (nil, errSecUnimplemented) }
}

private final class LATestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { self.current = start }
    var now: Date { lock.withLock { current } }
    var nowMs: Int64 { Int64(now.timeIntervalSince1970 * 1_000) }
    func advance(seconds: TimeInterval) { lock.withLock { current = Date(timeIntervalSinceReferenceDate: current.timeIntervalSinceReferenceDate + seconds) } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

private struct LATestCredStore: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@MainActor
private final class SpyLiveActivityHook: AccountSessionFleetFrameConsuming {
    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot = .unavailable
    var reconcileCount = 0; var policyChangeCount = 0
    var receivedFrames: [FleetSnapshotWireFrame] = []; var signals: [String] = []
    func startAndReconcile() async { reconcileCount += 1 }
    func handleFleetSignal(reason: String) async { signals.append(reason) }
    func handlePolicyOrPreferenceChange() async { policyChangeCount += 1 }
    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async { receivedFrames.append(frame) }
    func prepareForClose(reason: AccountCloseReason) {}
    func stop(reason: AccountCloseReason) async {}
}

private func laJSON(_ req: URLRequest, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let (data, resp) = StubHTTPTransport.response(for: req, status: status, body: body)
    return (resp, data)
}

private func laPolicyJSON(
    rev: Int = 1, epoch: Int = 1, mode: String = "full", leaseUntilMs: Int64?,
    globalHide: Bool = false, badge: Bool = false, timeSensitive: Bool = false,
    liveActivity: Bool = true, v2: Bool = true
) -> String {
    let leasePart = leaseUntilMs.map(String.init) ?? "null"
    return """
    {"policy_revision":\(rev),"privacy_epoch":\(epoch),"privacy_mode":"\(mode)","full_preview_lease_until_ms":\(leasePart),"global_hide_preview":\(globalHide),"badge_enabled":\(badge),"time_sensitive_enabled":\(timeSensitive),"live_activity_enabled":\(liveActivity),"supports_versioned_work_item_actions":\(v2)}
    """
}

@Suite("RFC-0002 Track A3 — Device Policy, Privacy Gate, Dual-Domain Freshness, Teardown & Fleet WS", .serialized)
@MainActor
struct LiveActivityAndWidgetRefreshTests {
    private struct Fixture {
        let env: AppEnvironment
        let session: AccountSession
        let store: AppStore
        let lock: AppLockCoordinator
        let bindingStore: APNsBindingKeychainStore
        let transportProvider: MutableDeviceBindingSnapshotProvider
        let gateCache: HCFleetLocalPrivacyGateCache
        let snapshotStore: HCSystemSnapshotStore
        let coordinator: APNsDevicePolicyCoordinator
        let spyLA: SpyLiveActivityHook
        let clock: LATestClock
        let rootDir: URL
        let defaults: UserDefaults
        let suiteName: String
        let accountHash: String
        let serverURL: String
    }

    private func makeFixture(
        transport: StubHTTPTransport,
        startDate: Date = Date(timeIntervalSince1970: 1_766_880_000),
        bindingBacking: LATestKeychainBacking = LATestKeychainBacking(),
        serverURL: String = "https://fleet.example.com",
        userId: String = "u42",
        activeInstanceIDsProvider: (@MainActor () -> [String])? = nil
    ) throws -> Fixture {
        let suite = "io.happyclaw.la.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-la-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let clock = LATestClock(startDate)
        let env = AppEnvironment(
            keychain: LATestCredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: dir,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(reason: .switchAccount, state: .live, serverURL: serverURL, username: "alice")
        let store = session.store
        store.serverURLString = serverURL
        store.currentUser = UserPublic(id: userId, username: "alice", displayName: "Alice", role: "member")
        store.apiClient = store.makeAPIClient(baseURL: try #require(URL(string: serverURL)), sessionToken: "session-tok")
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:main", name: "Secret Workspace", folder: "main", workMode: "multi")]
        store.sessionsByWorkspace["web:main"] = [SessionInfo(id: "s1", name: "Secret Session", status: "idle", createdAt: "2026-12-28T00:00:00Z")]

        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded }, wallNow: { clock.now })
        let bindingStore = APNsBindingKeychainStore(service: "io.happyclaw.test.bind.\(suite)", backing: bindingBacking)
        let transportProvider = MutableDeviceBindingSnapshotProvider(initialGeneration: 7)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let spyLA = SpyLiveActivityHook()
        let coordinator = APNsDevicePolicyCoordinator(
            session: session,
            bindingStore: bindingStore,
            transportProvider: transportProvider,
            expectedSessionGeneration: 7,
            appLock: lock,
            preferences: env.preferences,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            now: { clock.now },
            activeInstanceIDsProvider: activeInstanceIDsProvider,
            timeSensitiveEnabledProvider: { false }
        )
        session.devicePolicyCoordinator = coordinator
        session.liveActivityCoordinator = spyLA
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: ServerURLPolicy.normalize(serverURL), userId: userId)
        return Fixture(
            env: env, session: session, store: store, lock: lock, bindingStore: bindingStore,
            transportProvider: transportProvider, gateCache: gateCache, snapshotStore: snapshotStore,
            coordinator: coordinator, spyLA: spyLA, clock: clock, rootDir: dir, defaults: defaults,
            suiteName: suite, accountHash: accountHash, serverURL: serverURL
        )
    }

    private func cleanup(_ f: Fixture) async {
        await f.env.closeCurrentSession(reason: .cancelled)?.value
        f.defaults.removePersistentDomain(forName: f.suiteName)
        try? FileManager.default.removeItem(at: f.rootDir)
    }

    // MARK: - 1. Six-Scenario Unified `canPublishPlaintext` & 7-Point Gate Matrix (RFC §6.2)

    @Test("Six scenarios: offline unlock, dropped PUT, global APNS_HIDE_PREVIEW without channel, legacy server, near-expiry clamp, 15m TTL + rollback + epoch race")
    func sixScenarioCanPublishPlaintextAndGateMatrix() async throws {
        let bindingId = "11111111-2222-4333-8444-555555555555"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let failPolicyPut = LockedBox<Bool>(false)
        let globalHideOnServer = LockedBox<Bool>(false)
        let statusAvailable = LockedBox<Bool>(true)
        let statusReportsPreview = LockedBox<Bool>(true)
        let serverLeaseDeltaMs = LockedBox<Int64>(7 * 86_400_000)

        let transport = StubHTTPTransport()
        let f = try makeFixture(transport: transport)
        let clock = f.clock
        defer { Task { @MainActor in await cleanup(f) } }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock.nowMs + serverLeaseDeltaMs.value
            if path == "/api/push/apns/status" {
                let hideField = statusReportsPreview.value ? ",\"hide_preview\":\(globalHideOnServer.value)" : ""
                return laJSON(req, body: "{\"available\":\(statusAvailable.value),\"mode\":\"direct\"\(hideField),\"device_count\":1,\"devices\":[],\"device_bind_supported\":true,\"live_activity_supported\":true}")
            }
            if path == "/api/push/apns/device-bind" {
                let pol = laPolicyJSON(rev: 1, epoch: 1, mode: "full", leaseUntilMs: leaseMs, globalHide: globalHideOnServer.value)
                return laJSON(req, body: "{\"success\":true,\"reused\":false,\"binding_id\":\"\(bindingId)\",\"binding_tag\":\"\(bindingTag)\",\"binding_epoch\":1,\"server_generation\":1,\"binding_token_revision\":1,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                if failPolicyPut.value {
                    return laJSON(req, status: 503, body: #"{"error":"offline"}"#)
                }
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let mode = (body["privacy_mode"] as? String) ?? "full"
                let minEpoch = (body["minimum_privacy_epoch"] as? Int) ?? 1
                let pol = laPolicyJSON(rev: 2, epoch: minEpoch, mode: mode, leaseUntilMs: leaseMs, globalHide: globalHideOnServer.value)
                return laJSON(req, body: "{\"success\":true,\"applied\":true,\"binding_id\":\"\(bindingId)\",\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-presence" {
                return laJSON(req, body: "{\"success\":true,\"ttl_seconds\":90,\"full_preview_lease_until_ms\":\(leaseMs),\"global_hide_preview\":\(globalHideOnServer.value)}")
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        // Baseline: online activation establishes plaintext eligibility.
        await f.coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(f.coordinator.activationState == .registered)
        #expect(f.coordinator.canPublishPlaintext())
        #expect(f.transportProvider.currentBindingSnapshot()?.bindingId == bindingId)
        #expect(f.spyLA.reconcileCount == 1)

        // Scenario (1) & (2): Offline disable App Lock (PUT fails / response dropped) MUST stay redacted.
        #expect(await f.lock.setEnabled(true))
        await f.coordinator.handleAppLockToggle(enabled: true)
        #expect(!f.coordinator.canPublishPlaintext())

        failPolicyPut.value = true
        #expect(await f.lock.setEnabled(false))
        await f.coordinator.handleAppLockToggle(enabled: false)
        #expect(f.coordinator.pendingPolicySync == true)
        #expect(!f.coordinator.canPublishPlaintext())
        let gateOffline = try #require(f.gateCache.currentGate())
        #expect(gateOffline.redacted == true)
        #expect(gateOffline.allowedFleetInstanceIds.isEmpty)
        let snapOffline = try f.snapshotStore.read()
        #expect(snapOffline.redactionState != .none)
        #expect(snapOffline.workspaces.isEmpty)

        // Recover online PUT -> plaintext restored with empty initial allowlist.
        failPolicyPut.value = false
        await f.coordinator.syncPrivacyPolicyIfNeeded(reason: "reconnect")
        #expect(f.coordinator.canPublishPlaintext())
        let gateRecovered = try #require(f.gateCache.currentGate())
        #expect(gateRecovered.redacted == false)
        #expect(gateRecovered.allowedFleetInstanceIds.isEmpty)

        // Scenario (5): Near-expiry server lease (120s left < 900s) clamps gate lease to server lease.
        serverLeaseDeltaMs.value = 120_000
        await f.coordinator.sendForegroundPresenceIfEligible()
        let expectedClampedLease = f.clock.nowMs + 120_000
        #expect(f.coordinator.currentPlaintextLeaseExpiresAtMs() == expectedClampedLease)
        #expect(f.gateCache.currentGate()?.leaseExpiresAtMs == expectedClampedLease)

        // Restore 7d lease for Scenario (6): 15m TTL expiry & wall-clock rollback & out-of-order epoch race.
        serverLeaseDeltaMs.value = 7 * 86_400_000
        await f.coordinator.sendForegroundPresenceIfEligible()
        #expect(f.coordinator.canPublishPlaintext())
        let confirmedMs = try #require(f.coordinator.globalPreviewConfirmedAtMs)
        #expect(f.coordinator.admitLiveActivityInstanceIfEligible(fleetInstanceId: "inst-good", createdPrivacyEpoch: f.coordinator.localMinAllowedPrivacyEpoch, contentRedacted: false))
        #expect(f.gateCache.allowsLiveActivityPlaintext(
            contentRedacted: false, accountHash: f.accountHash, bindingTag: bindingTag,
            fleetInstanceId: "inst-good", privacyEpoch: f.coordinator.localMinAllowedPrivacyEpoch, nowMs: f.clock.nowMs
        ))

        // 15m (900s) stale global confirmation -> MUST reject plaintext even though server lease is 7d!
        #expect(!f.coordinator.canPublishPlaintext(atMs: confirmedMs + 900_000))
        #expect(f.coordinator.currentPlaintextLeaseExpiresAtMs(atMs: confirmedMs + 900_000) == nil)

        // Wall-clock rolled backwards by 1 hour -> BOTH coordinator and 7-point gate fail closed!
        let rolledBackMs = confirmedMs - 3_600_000
        #expect(!f.coordinator.canPublishPlaintext(atMs: rolledBackMs))
        #expect(!f.gateCache.allowsLiveActivityPlaintext(
            contentRedacted: false, accountHash: f.accountHash, bindingTag: bindingTag,
            fleetInstanceId: "inst-good", privacyEpoch: f.coordinator.localMinAllowedPrivacyEpoch, nowMs: rolledBackMs
        ))

        // Out-of-order globalPrivacyRequestEpoch race: in-flight presence started before WS tightening is dropped!
        let staleStartedEpoch = f.coordinator.beginGlobalPrivacyRequest()
        f.coordinator.handleWebSocketGlobalHidePreview(true)
        #expect(f.coordinator.latestGlobalHidePreview == true)
        #expect(!f.coordinator.canPublishPlaintext())
        #expect(f.coordinator.globalPrivacyRequestEpoch > staleStartedEpoch)
        // Late `false` response started before tightening MUST be ignored!
        f.coordinator.observeGlobalHidePreview(false, reportsPreviewPolicy: true, startedEpoch: staleStartedEpoch)
        #expect(f.coordinator.latestGlobalHidePreview == true)
        #expect(!f.coordinator.canPublishPlaintext())

        // Scenario (3): `APNS_HIDE_PREVIEW=true` even when `available: false` forces all surfaces redacted.
        globalHideOnServer.value = true
        statusAvailable.value = false
        await f.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(f.coordinator.latestGlobalHidePreview == true)
        #expect(!f.coordinator.canPublishPlaintext())

        // Scenario (4): Server without preview policy (`reportsPreviewPolicy == false`) fails closed.
        statusReportsPreview.value = false
        f.coordinator.observeGlobalHidePreview(false, reportsPreviewPolicy: false, startedEpoch: f.coordinator.beginGlobalPrivacyRequest())
        #expect(!f.coordinator.serverReportsPreviewPolicy)
        #expect(!f.coordinator.canPublishPlaintext())
    }

    // MARK: - 2. Cross-Device `privacy_epoch` Monotonic Convergence & Ceiling Rebind

    @Test("full(2) -> offline lock -> offline unlock -> final PUT(minimum_privacy_epoch=4) restores plaintext while old epoch=2 stays permanently redacted")
    func offlineLockUnlockMonotonicPrivacyEpochConvergence() async throws {
        let bindingId = "44444444-2222-4333-8444-555555555555"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let putOffline = LockedBox<Bool>(false)
        let lastRequestedMinEpoch = LockedBox<Int?>(nil)
        let transport = StubHTTPTransport()
        let f = try makeFixture(transport: transport)
        let clock = f.clock
        defer { Task { @MainActor in await cleanup(f) } }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock.nowMs + 7 * 86_400_000
            if path == "/api/push/apns/status" {
                return laJSON(req, body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#)
            }
            if path == "/api/push/apns/device-bind" {
                let pol = laPolicyJSON(rev: 2, epoch: 2, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"reused\":false,\"binding_id\":\"\(bindingId)\",\"binding_tag\":\"\(bindingTag)\",\"binding_epoch\":1,\"server_generation\":1,\"binding_token_revision\":1,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                if putOffline.value { return laJSON(req, status: 503, body: #"{"error":"offline"}"#) }
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let minEpoch = (body["minimum_privacy_epoch"] as? Int) ?? 2
                let mode = (body["privacy_mode"] as? String) ?? "full"
                lastRequestedMinEpoch.value = minEpoch
                let pol = laPolicyJSON(rev: 5, epoch: minEpoch, mode: mode, leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"applied\":true,\"binding_id\":\"\(bindingId)\",\"policy\":\(pol)}")
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        await f.coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(f.coordinator.confirmedPolicy?.privacyEpoch == 2)
        #expect(f.coordinator.localMinAllowedPrivacyEpoch == 2)
        #expect(f.coordinator.admitLiveActivityInstanceIfEligible(fleetInstanceId: "old-epoch-2", createdPrivacyEpoch: 2, contentRedacted: false))

        // Go offline: toggle App Lock ON (floor 2 -> 3) then OFF (floor 3 -> 4) while offline.
        putOffline.value = true
        #expect(await f.lock.setEnabled(true))
        await f.coordinator.handleAppLockToggle(enabled: true)
        #expect(f.coordinator.localMinAllowedPrivacyEpoch == 3)
        #expect(f.coordinator.revokedFleetInstanceIds.contains("old-epoch-2"))

        #expect(await f.lock.setEnabled(false))
        await f.coordinator.handleAppLockToggle(enabled: false)
        #expect(f.coordinator.localMinAllowedPrivacyEpoch == 4)
        #expect(!f.coordinator.canPublishPlaintext())

        // Come back online: single convergence PUT sends `minimum_privacy_epoch = 4`.
        putOffline.value = false
        await f.coordinator.syncPrivacyPolicyIfNeeded(reason: "online_recovery")
        #expect(lastRequestedMinEpoch.value == 4)
        #expect(f.coordinator.canPublishPlaintext())

        // Old epoch=2 instance (even an unknown late remote start) is NEVER allowed plaintext!
        #expect(!f.coordinator.admitLiveActivityInstanceIfEligible(fleetInstanceId: "unknown-late-epoch-2", createdPrivacyEpoch: 2, contentRedacted: false))
        #expect(!f.gateCache.allowsLiveActivityPlaintext(
            contentRedacted: false, accountHash: f.accountHash, bindingTag: bindingTag,
            fleetInstanceId: "old-epoch-2", privacyEpoch: 2, nowMs: f.clock.nowMs
        ))

        // Fresh epoch=4 instance IS admitted and allowed plaintext!
        #expect(f.coordinator.admitLiveActivityInstanceIfEligible(fleetInstanceId: "fresh-epoch-4", createdPrivacyEpoch: 4, contentRedacted: false))
        #expect(f.gateCache.allowsLiveActivityPlaintext(
            contentRedacted: false, accountHash: f.accountHash, bindingTag: bindingTag,
            fleetInstanceId: "fresh-epoch-4", privacyEpoch: 4, nowMs: f.clock.nowMs
        ))
    }

    @Test("Cold-start recovery reuses binding_epoch, aligns 9-field ConfirmedDevicePolicy, heals after unlink, and never downgrades on 5xx status probe")
    func coldRecoveryReuseAndStatus5xxNoDowngrade() async throws {
        let bindingBacking = LATestKeychainBacking()
        let bindingId = "55555555-2222-4333-8444-555555555555"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let statusFail5xx = LockedBox<Bool>(true)
        let bindEpochsSeen = LockedBox<[Int]>([])
        let policyPutCount = LockedBox<Int>(0)
        let serverLiveActivityEnabled = LockedBox<Bool>(true)

        let transport = StubHTTPTransport()
        let f1 = try makeFixture(transport: transport, bindingBacking: bindingBacking)
        let clock1 = f1.clock
        defer { Task { @MainActor in await cleanup(f1) } }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock1.nowMs + 7 * 86_400_000
            if path == "/api/push/apns/status" {
                if statusFail5xx.value { return laJSON(req, status: 503, body: #"{"error":"unavailable"}"#) }
                return laJSON(req, body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#)
            }
            if path == "/api/push/apns/device-bind" {
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let epoch = (body["binding_epoch"] as? Int) ?? 0
                bindEpochsSeen.withLock { $0.append(epoch) }
                let reused = bindEpochsSeen.value.count > 1 && epoch == bindEpochsSeen.value.first
                let pol = laPolicyJSON(rev: 2, epoch: 1, mode: "full", leaseUntilMs: leaseMs, liveActivity: serverLiveActivityEnabled.value)
                return laJSON(req, body: "{\"success\":true,\"reused\":\(reused),\"binding_id\":\"\(bindingId)\",\"binding_tag\":\"\(bindingTag)\",\"binding_epoch\":\(epoch),\"server_generation\":1,\"binding_token_revision\":3,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                policyPutCount.withLock { $0 += 1 }
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let minEpoch = (body["minimum_privacy_epoch"] as? Int) ?? 1
                let pol = laPolicyJSON(rev: 3, epoch: minEpoch, mode: "full", leaseUntilMs: leaseMs, liveActivity: true)
                return laJSON(req, body: "{\"success\":true,\"applied\":true,\"binding_id\":\"\(bindingId)\",\"policy\":\(pol)}")
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        // 1. 5xx on GET /status MUST NOT downgrade `APNsRegistrationMode` to `.legacyConfirmed`!
        await f1.coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(await f1.store.apiClient?.currentAPNsRegistrationMode() == .unresolved)
        #expect(f1.coordinator.activationState == .authenticated)

        // 2. Online initial interactive bind establishes epoch=1.
        statusFail5xx.value = false
        await f1.coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(f1.coordinator.activationState == .registered)
        #expect(bindEpochsSeen.value == [1])
        let putsAfterInitial = policyPutCount.value

        // 3. Cold restore `.restoredLive` with all 9 fields matching REUSES epoch=1 and skips redundant PUT!
        await f1.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(bindEpochsSeen.value == [1, 1])
        #expect(policyPutCount.value == putsAfterInitial)

        // 4. Cold restore when 1 of 9 fields drifts (`liveActivityEnabled: false`) triggers convergence PUT!
        serverLiveActivityEnabled.value = false
        await f1.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(bindEpochsSeen.value == [1, 1, 1])
        #expect(policyPutCount.value == putsAfterInitial + 1)

        // 5. Simulate ENOSPC `unlink` of `privacy-gate.json` before restart -> cold start self-heals floor upwards & forces PUT!
        serverLiveActivityEnabled.value = true
        f1.gateCache.unlinkAllSensitiveFiles(in: f1.rootDir)
        #expect(f1.gateCache.currentGate() == nil)
        let floorBeforeHeal = f1.coordinator.localMinAllowedPrivacyEpoch
        await f1.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(f1.coordinator.localMinAllowedPrivacyEpoch > floorBeforeHeal)
        #expect(policyPutCount.value == putsAfterInitial + 2)
    }

    @Test("Presence sends renew_full_preview only when full && !pendingPolicySync; omits when App Lock is enabled or policy sync pending")
    func presenceRenewFullPreviewGate() async throws {
        let bindingId = "66666666-2222-4333-8444-555555555555"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let presenceBodies = LockedBox<[[String: Any]]>([])
        let transport = StubHTTPTransport()
        let f = try makeFixture(transport: transport)
        let clock = f.clock
        defer { Task { @MainActor in await cleanup(f) } }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock.nowMs + 7 * 86_400_000
            if path == "/api/push/apns/status" {
                return laJSON(req, body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#)
            }
            if path == "/api/push/apns/device-bind" {
                let pol = laPolicyJSON(rev: 4, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"reused\":false,\"binding_id\":\"\(bindingId)\",\"binding_tag\":\"\(bindingTag)\",\"binding_epoch\":1,\"server_generation\":1,\"binding_token_revision\":1,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                return laJSON(req, status: 503, body: #"{"error":"offline"}"#)
            }
            if path == "/api/push/apns/device-presence" {
                if let data = req.httpBody, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    presenceBodies.withLock { $0.append(obj) }
                }
                return laJSON(req, body: "{\"success\":true,\"ttl_seconds\":90,\"full_preview_lease_until_ms\":\(leaseMs),\"global_hide_preview\":false}")
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        // Pre-seed confirmedPolicySummary AND matching non-redacted privacy-gate.json so cold restore reuses cleanly without PUT.
        let leaseMs = f.clock.nowMs + 7 * 86_400_000
        try f.gateCache.write(HCFleetLocalPrivacyGate(
            accountHash: f.accountHash, bindingTag: bindingTag, privacyGeneration: 0,
            minAllowedPrivacyEpoch: 1, redacted: false, allowedFleetInstanceIds: [],
            revokedFleetInstanceIds: [], leaseExpiresAtMs: f.clock.nowMs + 900_000, updatedAtMs: f.clock.nowMs
        ), to: f.rootDir)
        try f.bindingStore.save(APNsPersistedBindingRecord(
            normalizedServerURL: ServerURLPolicy.normalize(f.serverURL),
            bindingEpoch: 1,
            userId: "u42",
            accountHash: f.accountHash,
            bindingId: bindingId,
            bindingTag: bindingTag,
            serverGeneration: 1,
            confirmedPolicySummary: ConfirmedDevicePolicy(
                policyRevision: 4, privacyEpoch: 1, privacyMode: .full, fullPreviewLeaseUntilMs: leaseMs,
                globalHidePreview: false, badgeEnabled: false, timeSensitiveEnabled: false,
                liveActivityEnabled: true, supportsVersionedWorkItemActions: true
            )
        ))
        await f.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(f.coordinator.activationState == .registered)

        // 1. Clean full state -> renew_full_preview == true & expected_policy_revision == 4
        await f.coordinator.sendForegroundPresenceIfEligible()
        let first = try #require(presenceBodies.value.last)
        #expect((first["renew_full_preview"] as? Bool) == true)
        #expect((first["expected_policy_revision"] as? Int) == 4)

        // 2. Offline App Lock enable (PUT fails -> pendingPolicySync == true) -> renew_full_preview omitted!
        #expect(await f.lock.setEnabled(true))
        await f.coordinator.handleAppLockToggle(enabled: true)
        await f.coordinator.sendForegroundPresenceIfEligible()
        let second = try #require(presenceBodies.value.last)
        #expect(second["renew_full_preview"] == nil)
        #expect(second["expected_policy_revision"] == nil)
    }

    // MARK: - 3. Teardown Versioned Unregistration & Zero Global Token Fallback

    @Test("Teardown removes global APNsPushCenter token fallback and awaits in-flight flush registrationId for bound unregister")
    func teardownVersionedUnregisterAndZeroGlobalFallback() async throws {
        let bindingId = "77777777-2222-4333-8444-555555555555"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let unregisteredPayloads = LockedBox<[[String: Any]]>([])
        let transport = StubHTTPTransport()
        let f = try makeFixture(transport: transport)
        let clock = f.clock
        defer { Task { @MainActor in await cleanup(f) } }

        // Plant an unrelated global token on APNsPushCenter.shared that belongs to another session
        // (detaching `onTokenReceived` so it isn't synced into THIS session's store).
        let previousOnToken = APNsPushCenter.shared.onTokenReceived
        APNsPushCenter.shared.onTokenReceived = nil
        APNsPushCenter.shared.handleRegisteredDeviceToken(Data([0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22]))
        defer {
            APNsPushCenter.shared.onTokenReceived = previousOnToken
            APNsPushCenter.shared.clearServerRegistration()
        }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock.nowMs + 7 * 86_400_000
            if path == "/api/push/apns/status" {
                return laJSON(req, body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#)
            }
            if path == "/api/push/apns/device-bind" {
                let pol = laPolicyJSON(rev: 1, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"reused\":false,\"binding_id\":\"\(bindingId)\",\"binding_tag\":\"\(bindingTag)\",\"binding_epoch\":1,\"server_generation\":1,\"binding_token_revision\":1,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                let pol = laPolicyJSON(rev: 2, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"applied\":true,\"binding_id\":\"\(bindingId)\",\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/register" {
                return laJSON(req, body: #"{"success":true,"configured":true,"mode":"direct","registration_id":"reg-uuid-777"}"#)
            }
            if path == "/api/push/apns/unregister" {
                if let data = req.httpBody, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    unregisteredPayloads.withLock { $0.append(obj) }
                }
                return laJSON(req, body: #"{"success":true}"#)
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        // Queue token while mode is `.unresolved` -> zero network request yet, flushed on `.bound(identity)`!
        let sessionToken = "aabbccddeeff00112233445566778899"
        await f.store.syncAPNsTokenToServer(sessionToken)
        #expect(await f.store.apiClient?.pendingOrdinaryAPNsRegistration()?.deviceTokenHex == sessionToken)

        await f.coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(f.coordinator.activationState == .registered)
        #expect(f.coordinator.currentBindingRecord()?.ordinaryRegistrationId(bindingId: bindingId, token: sessionToken) == "reg-uuid-777")

        let capturedClient = f.store.apiClient
        await f.env.closeCurrentSession(reason: .signOut())?.value

        #expect(await capturedClient?.currentAPNsRegistrationMode() == .revoked)
        // Only our session's token was unregistered with versioned `(binding_id, registration_id, device_secret)`.
        // The unrelated global token `"9988776655443322"` was NEVER unregistered!
        #expect(unregisteredPayloads.value.count == 1)
        let payload = try #require(unregisteredPayloads.value.first)
        #expect((payload["device_token"] as? String) == sessionToken)
        #expect((payload["binding_id"] as? String) == bindingId)
        #expect((payload["registration_id"] as? String) == "reg-uuid-777")
        #expect((payload["device_secret"] as? String)?.count == 64)
    }

    // MARK: - 4. Dual-Domain Freshness, Targeted Widget Reload & `SocketEventProjector+Fleet`

    @Test("Dual-domain freshness isolates Status vs Activity, preserves timestamps on redaction, and SocketEventProjector+Fleet enforces bindingTag & globalHidePreview")
    func dualDomainFreshnessAndFleetProjector() async throws {
        let bindingId = "88888888-2222-4333-8444-555555555555"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let transport = StubHTTPTransport()
        let f = try makeFixture(transport: transport)
        let clock = f.clock
        defer { Task { @MainActor in await cleanup(f) } }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock.nowMs + 7 * 86_400_000
            if path == "/api/push/apns/status" {
                return laJSON(req, body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#)
            }
            if path == "/api/push/apns/device-bind" {
                let pol = laPolicyJSON(rev: 1, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"reused\":false,\"binding_id\":\"\(bindingId)\",\"binding_tag\":\"\(bindingTag)\",\"binding_epoch\":1,\"server_generation\":1,\"binding_token_revision\":1,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                let pol = laPolicyJSON(rev: 2, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"applied\":true,\"binding_id\":\"\(bindingId)\",\"policy\":\(pol)}")
            }
            if path == "/api/inbox/pending-questions" {
                return laJSON(req, status: 500, body: #"{"error":"upstream timeout"}"#)
            }
            if path.hasSuffix("/messages") {
                return laJSON(req, status: 500, body: #"{"error":"timeout"}"#)
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        await f.coordinator.activateIfAuthenticated(reason: .interactiveSignIn)
        #expect(f.coordinator.canPublishPlaintext())

        // 1. Partial/failed inbox questions fetch returns non-fresh outcome and does NOT advance `statusUpdatedAt`.
        let qOutcome = await f.store.refreshInboxQuestionsWithOutcome()
        #expect(!qOutcome.isFreshSuccess)
        #expect(SystemIntegrationCoordinator.currentFreshnessTimestamps(for: f.store).statusUpdatedAt == nil)

        // 2. SocketEventProjector+Fleet rejects foreign `bindingTag` frame completely.
        let foreignFrame = FleetSnapshotWireFrame(
            fleetInstanceId: "f-foreign", createdPrivacyEpoch: 1, bindingTag: "0000000000000000",
            globalHidePreview: true, rev: 1, eventTs: 1_766_880_010, state: "active",
            contentState: HCFleetWireState(rev: 1, eventTs: 1_766_880_010, working: 1, redacted: false)
        )
        let projector = SocketEventProjector(store: f.store)
        projector.applyCommittedSocketEvent(.fleetSnapshot(foreignFrame))
        for _ in 0..<10 { await Task.yield() }
        #expect(f.spyLA.receivedFrames.isEmpty)
        #expect(f.coordinator.latestGlobalHidePreview == false)

        // 3. Valid `fleet_snapshot` advances ONLY `activityUpdatedAt` (not `statusUpdatedAt`) and delivers to hook.
        let validFrame = FleetSnapshotWireFrame(
            fleetInstanceId: "f-valid-1", createdPrivacyEpoch: 1, bindingTag: bindingTag,
            globalHidePreview: false, rev: 2, eventTs: 1_766_880_020, state: "active",
            contentState: HCFleetWireState(rev: 2, eventTs: 1_766_880_020, working: 2, redacted: false)
        )
        projector.applyCommittedSocketEvent(.fleetSnapshot(validFrame))
        for _ in 0..<10 { await Task.yield() }
        #expect(f.spyLA.receivedFrames.count == 1)
        let tsAfterWS = SystemIntegrationCoordinator.currentFreshnessTimestamps(for: f.store)
        #expect(tsAfterWS.activityUpdatedAt != nil)
        #expect(tsAfterWS.statusUpdatedAt == nil)
        #expect(f.coordinator.allowedFleetInstanceIds.contains("f-valid-1"))

        // 4. `entityKey` includes `bindingTag` and redaction rewrite preserves `activityUpdatedAt` / `statusUpdatedAt`.
        let content = SystemIntegrationCoordinator.systemSnapshotContent(for: f.store, appLock: f.lock)
        let expectedKey = HCSystemSnapshotContent.WorkspaceSummary.makeEntityKey(
            accountHash: f.accountHash, bindingTag: bindingTag, workspaceJid: "web:main"
        )
        #expect(content.workspaces.first?.entityKey == expectedKey)

        let reloadedKinds = LockedBox<[Set<String>]>([])
        SystemIntegrationCoordinator.publishSystemSnapshot(
            for: f.store, appLock: f.lock,
            snapshotStoreProvider: { f.snapshotStore },
            reloadWidgetKinds: { kinds in reloadedKinds.withLock { $0.append(kinds) } }
        )
        let snapBeforeLock = try f.snapshotStore.read()
        #expect(snapBeforeLock.activityUpdatedAt == tsAfterWS.activityUpdatedAt)
        #expect(reloadedKinds.value.count == 1)

        // Advance clock by 30s and tighten via WS `globalHidePreview == true` -> redaction preserves `activityUpdatedAt`!
        f.clock.advance(seconds: 30)
        let tightenFrame = FleetSnapshotWireFrame(
            fleetInstanceId: "f-valid-1", createdPrivacyEpoch: 1, bindingTag: bindingTag,
            globalHidePreview: true, rev: 3, eventTs: 1_766_880_050, state: "active",
            contentState: HCFleetWireState(rev: 3, eventTs: 1_766_880_050, working: 2, redacted: true)
        )
        projector.applyCommittedSocketEvent(.fleetSnapshot(tightenFrame))
        for _ in 0..<10 { await Task.yield() }
        #expect(f.coordinator.latestGlobalHidePreview == true)
        #expect(!f.coordinator.canPublishPlaintext())
        #expect(f.spyLA.policyChangeCount >= 1)

        // Redaction rewrite via AppLockSecurityBridge preserves original `statusUpdatedAt` & `activityUpdatedAt`.
        let baseSnap = HCSystemSnapshot(
            updatedAt: .distantPast,
            statusUpdatedAt: Date(timeIntervalSince1970: 1_766_800_000),
            activityUpdatedAt: Date(timeIntervalSince1970: 1_766_810_000),
            content: content
        )
        let redacted = AppLockSecurityBridge.makePersistedSnapshot(
            base: baseSnap, appLock: f.lock, now: f.clock.now, privacyGeneration: 9, forcePrivacyPolicyRedaction: true
        )
        #expect(redacted.statusUpdatedAt == Date(timeIntervalSince1970: 1_766_800_000))
        #expect(redacted.activityUpdatedAt == Date(timeIntervalSince1970: 1_766_810_000))
        #expect(redacted.persistedAt == f.clock.now)
        #expect(redacted.privacyGeneration == 9)
        #expect(redacted.redactionState == .privacyPolicy)
        #expect(redacted.workspaces.isEmpty)
    }

    @Test("Local minAllowedPrivacyEpoch ceiling (999_999_999) triggers controlled rebind instead of submitting 1_000_000_000, and 409 stale_binding_epoch aborts without hijacking")
    func privacyEpochCeilingControlledRebindAndStaleEpochAbort() async throws {
        let bindingId1 = "99999999-2222-4333-8444-555555555555"
        let bindingId2 = "aaaaaaaa-2222-4333-8444-555555555555"
        let seenBindEpochs = LockedBox<[Int]>([])
        let seenMinEpochs = LockedBox<[Int]>([])
        let returnStaleEpoch = LockedBox<Bool>(false)
        let transport = StubHTTPTransport()
        let f = try makeFixture(transport: transport)
        let clock = f.clock
        defer { Task { @MainActor in await cleanup(f) } }

        try f.bindingStore.save(APNsPersistedBindingRecord(
            normalizedServerURL: ServerURLPolicy.normalize(f.serverURL),
            bindingEpoch: 1, userId: "u42", accountHash: f.accountHash,
            bindingId: bindingId1, bindingTag: APNsIdentityHashing.bindingTag(for: bindingId1),
            serverGeneration: 1, minAllowedPrivacyEpoch: HCFleetLocalPrivacyGate.maxPrivacyEpoch
        ))

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let leaseMs = clock.nowMs + 7 * 86_400_000
            if path == "/api/push/apns/status" {
                return laJSON(req, body: #"{"available":true,"mode":"direct","hide_preview":false,"device_count":1,"devices":[],"device_bind_supported":true,"live_activity_supported":true}"#)
            }
            if path == "/api/push/apns/device-bind" {
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let ep = (body["binding_epoch"] as? Int) ?? 0
                seenBindEpochs.withLock { $0.append(ep) }
                if returnStaleEpoch.value {
                    return laJSON(req, status: 409, body: #"{"code":"stale_binding_epoch","error":"stale"}"#)
                }
                let pol = laPolicyJSON(rev: 1, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"reused\":false,\"binding_id\":\"\(bindingId2)\",\"binding_tag\":\"\(APNsIdentityHashing.bindingTag(for: bindingId2))\",\"binding_epoch\":\(ep),\"server_generation\":1,\"binding_token_revision\":1,\"policy\":\(pol)}")
            }
            if path == "/api/push/apns/device-policy" {
                let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
                if let minEp = body["minimum_privacy_epoch"] as? Int {
                    seenMinEpochs.withLock { $0.append(minEp) }
                }
                let pol = laPolicyJSON(rev: 2, epoch: 1, mode: "full", leaseUntilMs: leaseMs)
                return laJSON(req, body: "{\"success\":true,\"applied\":true,\"binding_id\":\"\(bindingId2)\",\"policy\":\(pol)}")
            }
            return laJSON(req, body: #"{"success":true}"#)
        }

        // Ceiling 999_999_999 forces controlled rebind (epoch 1 -> 2) and resets privacy_epoch to 1!
        await f.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(seenBindEpochs.value == [2])
        #expect(f.coordinator.currentBindingIdentity?.bindingId == bindingId2)
        #expect(f.coordinator.localMinAllowedPrivacyEpoch == 1)
        #expect(seenMinEpochs.value.allSatisfy { $0 <= HCFleetLocalPrivacyGate.maxPrivacyEpoch })

        // 409 stale_binding_epoch must abort without incrementing binding_epoch further!
        returnStaleEpoch.value = true
        let epochBeforeStale = f.coordinator.currentBindingRecord()?.bindingEpoch ?? 0
        await f.coordinator.activateIfAuthenticated(reason: .restoredLive)
        #expect(f.coordinator.currentBindingRecord()?.bindingEpoch == epochBeforeStale)
    }

    @Test("PreferencesStore liveActivitiesEnabled defaults to true and persists changes")
    func preferencesStoreLiveActivitiesDefaultAndPersistence() throws {
        let suite = "io.happyclaw.prefs.la.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = PreferencesStore(userDefaults: defaults)
        #expect(prefs.liveActivitiesEnabled == true)
        var observed: [Bool] = []
        prefs.onLiveActivitiesEnabledChanged = { observed.append($0) }
        prefs.liveActivitiesEnabled = false
        #expect(observed == [false])
        #expect(defaults.bool(forKey: PreferencesStore.liveActivitiesEnabledKey) == false)

        let reloaded = PreferencesStore(userDefaults: defaults)
        #expect(reloaded.liveActivitiesEnabled == false)
    }
}
