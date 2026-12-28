import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class R2KeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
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

private final class R2CredStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult { .absent }
    func load(authenticationContext: AnyObject?) -> ServerCredentials? { nil }
    func loadUnprotected() -> ServerCredentials? { nil }
    func clear() {}
}

private final class R2ControllableConnection: EventTransportConnection, @unchecked Sendable {
    private let state = LockedBox<(closed: Bool, waiter: CheckedContinuation<EventTransportFrame, any Error>?)>((false, nil))

    func open() async throws {}

    func receive() async throws -> EventTransportFrame {
        try await withCheckedThrowingContinuation { cont in
            let alreadyClosed = state.withLock { s -> Bool in
                if s.closed { return true }
                s.waiter = cont
                return false
            }
            if alreadyClosed {
                cont.resume(throwing: URLError(.cancelled))
            }
        }
    }

    func close() {
        let waiter = state.withLock { s -> CheckedContinuation<EventTransportFrame, any Error>? in
            s.closed = true
            let w = s.waiter
            s.waiter = nil
            return w
        }
        waiter?.resume(throwing: URLError(.cancelled))
    }
}

@MainActor
private final class R2SpyLiveActivityHook: AccountSessionFleetFrameConsuming {
    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot = .unavailable
    var receivedFrames: [FleetSnapshotWireFrame] = []
    func startAndReconcile() async {}
    func handleFleetSignal(reason: String) async {}
    func handlePolicyOrPreferenceChange() async {}
    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async { receivedFrames.append(frame) }
    func prepareForClose(reason: AccountCloseReason) {}
    func stop(reason: AccountCloseReason) async {}
}

@MainActor
private func r2Settle(maxYields: Int = 300, until condition: () -> Bool) async {
    for _ in 0..<maxYields {
        if condition() { return }
        await Task.yield()
    }
}

private func r2PolicyJSON(rev: Int, epoch: Int, mode: String, leaseUntilMs: Int64) -> String {
    """
    {"policy_revision":\(rev),"privacy_epoch":\(epoch),"privacy_mode":"\(mode)","full_preview_lease_until_ms":\(leaseUntilMs),"global_hide_preview":false,"badge_enabled":false,"time_sensitive_enabled":false,"live_activity_enabled":true,"supports_versioned_work_item_actions":true}
    """
}

private func r2Response(_ req: URLRequest, status: Int = 200, body: String) -> (Data, HTTPURLResponse) {
    StubHTTPTransport.response(for: req, status: status, body: body)
}

@Suite("RFC-0002 Round 2 Review Regressions", .serialized)
@MainActor
struct RFC0002Round2RegressionTests {
    @Test("installTransportSnapshot cycles live WebSocket via resume() without killing it, and re-handshakes carrying bound headers")
    func webSocketRebindUsesResumeNeverDisconnect() async throws {
        let suite = "io.happyclaw.r2.wsrebind.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-r2-ws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let bindingId = "88888888-9999-4aaa-8bbb-cccccccccccc"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)

        let capturedRequests = LockedBox<[URLRequest]>([])
        let connections = LockedBox<[R2ControllableConnection]>([])
        let statusGate = LockedBox<(entered: Bool, released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, false, nil))
        let releaseStatus: @Sendable () -> Void = {
            let cont = statusGate.withLock { s -> CheckedContinuation<Void, Never>? in
                s.released = true
                let c = s.cont
                s.cont = nil
                return c
            }
            cont?.resume()
        }
        defer {
            releaseStatus()
            connections.withLock { $0 }.forEach { $0.close() }
        }

        let httpTransport = StubHTTPTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/api/push/apns/status"):
                await withCheckedContinuation { cont in
                    let immediate = statusGate.withLock { s -> Bool in
                        s.entered = true
                        if s.released { return true }
                        s.cont = cont
                        return false
                    }
                    if immediate { cont.resume() }
                }
                return r2Response(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return r2Response(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(r2PolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseUntilMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                return r2Response(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(r2PolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            default:
                return r2Response(req, body: "{}")
            }
        }

        let eventTransport = ClosureEventTransport { req in
            capturedRequests.withLock { $0.append(req) }
            let conn = R2ControllableConnection()
            connections.withLock { $0.append(conn) }
            return conn
        }

        let backing = R2KeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let lock = AppLockCoordinator(userDefaults: defaults)

        let env = AppEnvironment(
            keychain: R2CredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: httpTransport,
            eventTransport: eventTransport,
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: true,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: bindingStore,
            appLock: lock,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in R2SpyLiveActivityHook() }
        )

        let url = try #require(URL(string: "https://wsrebind.example.com"))
        let user = UserPublic(id: "u-ws", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: httpTransport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)

        // Wait until the first WebSocket handshake completes WITHOUT bound headers while activation is parked.
        await r2Settle(maxYields: 500) {
            statusGate.withLock { $0.entered } && session.store.wsConnected && capturedRequests.withLock { $0.count >= 1 }
        }
        #expect(session.store.wsConnected)
        let firstHandshake = try #require(capturedRequests.withLock { $0.first })
        #expect(firstHandshake.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader) == nil)

        // Release activation: installTransportSnapshot MUST call resume() (NOT disconnect()), cycling the live socket
        // so the second handshake carries X-HC-Binding-Id / X-HC-Device-Id / X-HC-Device-Secret and stays alive.
        releaseStatus()
        await r2Settle(maxYields: 500) {
            policy.activationState == .registered && capturedRequests.withLock { $0.count >= 2 } && session.store.wsConnected
        }
        #expect(policy.activationState == .registered)
        #expect(session.store.wsConnected)
        let handshakes = capturedRequests.withLock { $0 }
        #expect(handshakes.count >= 2)
        let boundHandshake = try #require(handshakes.last)
        #expect(boundHandshake.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.bindingIdHeader) == bindingId)
        #expect((boundHandshake.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceIdHeader) ?? "").isEmpty == false)
        #expect((boundHandshake.value(forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceSecretHeader) ?? "").isEmpty == false)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("Relaxing privacy writes open privacy-gate.json strictly BEFORE widget reload, and ENOSPC unlink still triggers widget reload")
    func privacyGateWrittenBeforeWidgetReloadOnRelaxAndReloadsOnEnospcUnlink() async throws {
        let suite = "io.happyclaw.r2.gateorder.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-r2-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseUntilMs = Int64((nowDate.timeIntervalSince1970 + 86_400 * 7) * 1_000)
        let bindingId = "99999999-aaaa-4bbb-8ccc-dddddddddddd"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)

        let httpTransport = StubHTTPTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/api/push/apns/status"):
                return r2Response(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return r2Response(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(r2PolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseUntilMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                return r2Response(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(r2PolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseUntilMs))}
                """)
            default:
                return r2Response(req, body: "{}")
            }
        }

        let backing = R2KeychainBacking()
        let bindingStore = APNsBindingKeychainStore(backing: backing)
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let lock = AppLockCoordinator(userDefaults: defaults)
        let observedGateRedactedAtReload = LockedBox<[Bool?]>([])

        let env = AppEnvironment(
            keychain: R2CredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: httpTransport,
            eventTransport: ClosureEventTransport { _ in R2ControllableConnection() },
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
            reloadWidgetTimelines: {
                observedGateRedactedAtReload.withLock { $0.append(gateCache.currentGate()?.redacted) }
            },
            coordinatorFactory: { _, _ in R2SpyLiveActivityHook() }
        )

        let url = try #require(URL(string: "https://gateorder.example.com"))
        let user = UserPublic(id: "u-gate", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: httpTransport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await r2Settle { policy.activationState == .registered }

        // On relax, every widget reload emitted by persistPrivacyGateAndSnapshot(tightening: false) MUST see
        // the freshly written `redacted == false` privacy-gate.json ALREADY on disk.
        let statesAtReload = observedGateRedactedAtReload.withLock { $0 }
        #expect(!statesAtReload.isEmpty)
        #expect(statesAtReload.last == false)

        // Simulate unwritable directory (ENOSPC/permission error) during tightenPrivacyLocally: reload MUST still fire.
        let blockingFile = dir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        let unwritableReloadCount = LockedBox<Int>(0)
        let unwritablePolicy = APNsDevicePolicyCoordinator(
            session: session,
            bindingStore: bindingStore,
            appLock: lock,
            privacyGateCache: HCFleetLocalPrivacyGateCache(directory: blockingFile),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: blockingFile) },
            reloadWidgetTimelines: { unwritableReloadCount.withLock { $0 += 1 } },
            now: { nowDate }
        )
        unwritablePolicy.tightenPrivacyLocally(reason: "enospc_test", bumpMinEpoch: false, additionalRevoked: [])
        #expect(unwritableReloadCount.withLock { $0 } == 1)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("SocketEventProjector rejects pre-bind fleet_snapshot frames when currentBindingIdentity is nil")
    func preBindFleetSnapshotFrameIsRejectedBySocketEventProjector() async throws {
        let suite = "io.happyclaw.r2.prebind.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-r2-prebind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let statusGate = LockedBox<(released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
        let releasePrebindGate: @Sendable () -> Void = {
            let c = statusGate.withLock { s -> CheckedContinuation<Void, Never>? in
                s.released = true
                let v = s.cont
                s.cont = nil
                return v
            }
            c?.resume()
        }
        let transport = StubHTTPTransport { req in
            if req.url?.path == "/api/push/apns/status" {
                await withCheckedContinuation { cont in
                    let immediate = statusGate.withLock { s -> Bool in
                        if s.released { return true }
                        s.cont = cont
                        return false
                    }
                    if immediate { cont.resume() }
                }
            }
            return r2Response(req, body: "{}")
        }
        defer { releasePrebindGate() }

        let spy = R2SpyLiveActivityHook()
        let env = AppEnvironment(
            keychain: R2CredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in R2ControllableConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: APNsBindingKeychainStore(backing: R2KeychainBacking()),
            appLock: AppLockCoordinator(userDefaults: defaults),
            privacyGateCache: HCFleetLocalPrivacyGateCache(directory: dir),
            snapshotStoreProvider: { HCSystemSnapshotStore(directory: dir) },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in spy }
        )

        let url = try #require(URL(string: "https://prebind.example.com"))
        let user = UserPublic(id: "u-pre", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        #expect(policy.currentBindingIdentity == nil)

        let frame = FleetSnapshotWireFrame(
            fleetInstanceId: "inst-prebind",
            createdPrivacyEpoch: 1,
            bindingTag: "0011223344556677",
            globalHidePreview: false,
            rev: 1,
            eventTs: 1_766_880_000,
            state: "active",
            contentState: HCFleetWireState(rev: 1, eventTs: 1_766_880_000, needsYou: 0, working: 1, failed: 0, done: 0, redacted: false, items: [])
        )
        SocketEventProjector(store: session.store).applyFleetSnapshotFrame(frame)
        await Task.yield()

        #expect(spy.receivedFrames.isEmpty)
        #expect(SystemIntegrationCoordinator.systemSnapshot(for: session.store).activityUpdatedAt == nil)

        releasePrebindGate()
        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("60s foreground presence heartbeats do not storm widget reloads, refresh near lease expiry, and fail closed when server clears lease")
    func foregroundPresenceDoesNotStormWidgetReloadsUntilLeaseNearExpiryOrRevocation() async throws {
        let suite = "io.happyclaw.r2.presencebudget.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-r2-pres-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_766_880_000))
        let bindingId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let presenceLeaseOverride = LockedBox<Int64?>(Int64((1_766_880_000 + 86_400 * 7) * 1_000))
        let reloadCount = LockedBox<Int>(0)

        let transport = StubHTTPTransport { req in
            let leaseMs = Int64((1_766_880_000 + 86_400 * 7) * 1_000)
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/api/push/apns/status"):
                return r2Response(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return r2Response(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(r2PolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                return r2Response(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(r2PolicyJSON(rev: 1, epoch: 2, mode: "full", leaseUntilMs: leaseMs))}
                """)
            case ("POST", "/api/push/apns/device-presence"):
                let leaseField: String = if let val = presenceLeaseOverride.withLock({ $0 }) { "\(val)" } else { "null" }
                return r2Response(req, body: """
                {"success":true,"global_hide_preview":false,"full_preview_lease_until_ms":\(leaseField)}
                """)
            default:
                return r2Response(req, body: "{}")
            }
        }

        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let env = AppEnvironment(
            keychain: R2CredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in R2ControllableConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { clock.withLock { $0 } },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: APNsBindingKeychainStore(backing: R2KeychainBacking()),
            appLock: AppLockCoordinator(userDefaults: defaults),
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: { reloadCount.withLock { $0 += 1 } },
            coordinatorFactory: { _, _ in R2SpyLiveActivityHook() }
        )

        let url = try #require(URL(string: "https://presbudget.example.com"))
        let user = UserPublic(id: "u-pres", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await r2Settle { policy.activationState == .registered }
        #expect(policy.canPublishPlaintext())
        let reloadsAfterActivation = reloadCount.withLock { $0 }

        // 3 consecutive 60s foreground presence heartbeats well within the 15m gate lease: ZERO extra widget reloads.
        for minute in 1...3 {
            clock.withLock { $0 = Date(timeIntervalSince1970: 1_766_880_000 + Double(minute * 60)) }
            await policy.sendForegroundPresenceIfEligible()
        }
        #expect(reloadCount.withLock { $0 } == reloadsAfterActivation)

        // Advance to 650s (250s remaining < 300s renewal threshold): presence heartbeat refreshes gate and reloads once.
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_766_880_000 + 650) }
        await policy.sendForegroundPresenceIfEligible()
        #expect(reloadCount.withLock { $0 } == reloadsAfterActivation + 1)

        // Server revokes plaintext lease (`full_preview_lease_until_ms: null`): must fail closed & tighten immediately.
        presenceLeaseOverride.withLock { $0 = nil }
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_766_880_000 + 710) }
        await policy.sendForegroundPresenceIfEligible()
        #expect(!policy.canPublishPlaintext())
        #expect(gateCache.currentGate()?.redacted == true)
        #expect(reloadCount.withLock { $0 } == reloadsAfterActivation + 2)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }

    @Test("pendingPolicySync converges automatically on network recovery and foreground resume with generation bump")
    func pendingPolicySyncRetriesOnNetworkRecoveryAndForegroundResumeWithGenerationBump() async throws {
        let suite = "io.happyclaw.r2.pendingpolicy.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-r2-pendpol-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let nowDate = Date(timeIntervalSince1970: 1_766_880_000)
        let leaseMs = Int64((1_766_880_000 + 86_400 * 7) * 1_000)
        let bindingId = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        let bindingTag = APNsIdentityHashing.bindingTag(for: bindingId)
        let failPolicyPut = LockedBox<Bool>(false)
        let policyPutCount = LockedBox<Int>(0)

        let transport = StubHTTPTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/api/push/apns/status"):
                return r2Response(req, body: #"{"configured":true,"mode":"direct","device_bind_supported":true,"hide_preview":false}"#)
            case ("POST", "/api/push/apns/device-bind"):
                return r2Response(req, body: """
                {"success":true,"reused":false,"binding_id":"\(bindingId)","binding_tag":"\(bindingTag)","binding_epoch":1,"server_generation":1,"binding_token_revision":0,"policy":\(r2PolicyJSON(rev: 0, epoch: 1, mode: "redacted", leaseUntilMs: leaseMs))}
                """)
            case ("PUT", "/api/push/apns/device-policy"):
                policyPutCount.withLock { $0 += 1 }
                if failPolicyPut.withLock({ $0 }) {
                    return r2Response(req, status: 503, body: #"{"error":"offline"}"#)
                }
                let reqJson = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let rev = (reqJson?["policy_revision"] as? Int) ?? 2
                let epoch = (reqJson?["minimum_privacy_epoch"] as? Int) ?? 2
                let mode = (reqJson?["privacy_mode"] as? String) ?? "full"
                return r2Response(req, body: """
                {"success":true,"applied":true,"binding_id":"\(bindingId)","policy":\(r2PolicyJSON(rev: rev, epoch: epoch, mode: mode, leaseUntilMs: leaseMs))}
                """)
            case ("POST", "/api/push/apns/device-presence"):
                return r2Response(req, body: """
                {"success":true,"global_hide_preview":false,"full_preview_lease_until_ms":\(leaseMs)}
                """)
            default:
                return r2Response(req, body: "{}")
            }
        }

        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let snapshotStore = HCSystemSnapshotStore(directory: dir)
        let env = AppEnvironment(
            keychain: R2CredStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            eventTransport: ClosureEventTransport { _ in R2ControllableConnection() },
            stateCacheDirectory: dir,
            isNetworkSatisfied: { true },
            now: { nowDate },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        env.configureLiveActivityWiring(
            bindingStore: APNsBindingKeychainStore(backing: R2KeychainBacking()),
            appLock: lock,
            privacyGateCache: gateCache,
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetTimelines: {},
            coordinatorFactory: { _, _ in R2SpyLiveActivityHook() }
        )

        let url = try #require(URL(string: "https://pendpol.example.com"))
        let user = UserPublic(id: "u-pp", username: "alice", role: "admin")
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport)
        let committed = try await env.commitAuthenticatedSession(client: client, url: url, user: user, token: "tok")
        #expect(committed)
        let session = try #require(env.currentSession)
        let policy = try #require(session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator)
        await r2Settle { policy.activationState == .registered }
        #expect(policy.canPublishPlaintext())

        // 1. Offline App Lock enable -> disable leaves pendingPolicySync == true and redacted.
        failPolicyPut.withLock { $0 = true }
        #expect(await lock.setEnabled(true))
        await policy.handleAppLockToggle(enabled: true)
        #expect(await lock.setEnabled(false))
        await policy.handleAppLockToggle(enabled: false)
        #expect(policy.pendingPolicySync)
        #expect(!policy.canPublishPlaintext())
        let genBeforeRecovery = policy.localPrivacyGeneration

        // 2. Network recovery calls retryLiveActivityActivationIfNeeded() -> converges PUT /device-policy!
        failPolicyPut.withLock { $0 = false }
        env.retryLiveActivityActivationIfNeeded()
        await r2Settle { !policy.pendingPolicySync && policy.canPublishPlaintext() }
        #expect(!policy.pendingPolicySync)
        #expect(policy.canPublishPlaintext())
        #expect(policy.localPrivacyGeneration > genBeforeRecovery)
        #expect(policy.allowedFleetInstanceIds.isEmpty)
        #expect(gateCache.currentGate()?.redacted == false)

        // 3. Offline App Lock enable -> online foreground resume (didResume) converges redacted PUT!
        failPolicyPut.withLock { $0 = true }
        #expect(await lock.setEnabled(true))
        await policy.handleAppLockToggle(enabled: true)
        #expect(policy.pendingPolicySync)
        let putsBeforeResume = policyPutCount.withLock { $0 }

        failPolicyPut.withLock { $0 = false }
        AppStoreSyncExecutor(store: session.store).didResume()
        await r2Settle { !policy.pendingPolicySync && policyPutCount.withLock { $0 } > putsBeforeResume }
        #expect(!policy.pendingPolicySync)
        #expect(policy.confirmedPolicy?.privacyMode == .redacted)

        let closeTask = env.closeCurrentSession(reason: .cancelled)
        await closeTask?.value
    }
}
