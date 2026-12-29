import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

final class LATestKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    let inaccessible = LockedBox(false)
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
        if inaccessible.value { return (errSecInteractionNotAllowed, nil) }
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
func testPushController(_ store: AppStore, directory: URL?, driver: (any FleetActivityDriver)? = nil) -> LiveActivityController {
    let server = ServerURLPolicy.normalize(store.serverURLString)
    return LiveActivityController(store: store, server: server, interactive: true,
        identityStore: APNsIdentityStore(server: server, backing: LATestKeychainBacking()),
        driver: driver, privacyStore: HCWidgetPrivacyStore(directory: directory), lockEnabled: false)
}

@MainActor
private final class TestDriver: FleetActivityDriver {
    var enabled = true, foreground = true
    let startToken: String? = "start"
    var activityReads = 0
    var existing: [HCFleetExistingActivity] = []
    var activities: [HCFleetExistingActivity] {
        get { activityReads += 1; return existing }
        set { existing = newValue }
    }
    var states: [HCFleetState] = []
    var ended: [String] = []
    let ends = AsyncStream.makeStream(of: String.self)
    func observe(_ controller: LiveActivityController, scope: AccountTaskScope) {}
    func start(_ state: HCFleetState, gate: HCWidgetPrivacyGate) { states.append(state) }
    func update(_ id: String, state: HCFleetState) async { states.append(state) }
    func end(_ id: String) async { ended.append(id); ends.continuation.yield(id) }
}

@MainActor
struct LiveActivityAndWidgetRefreshTests {
    @Test(arguments: [AccountCloseReason.signOut(), AccountCloseReason.switchAccount])
    func lifecycle(reason: AccountCloseReason) async throws {
        let serverURL = "https://fleet.example.com"
        let driver = TestDriver()
        let requests = LockedBox<[URLRequest]>([])
        let transport = StubHTTPTransport { req in
            requests.withLock { $0.append(req) }
            return StubHTTPTransport.response(for: req, body: """
            {"success":true,"ok":true,"session_tag":"tag","privacy_epoch":3,"global_hide_preview":false,"hide_preview":false,
             "full_preview_lease_until_ms":2000000000000}
            """)
        }
        let suite = "io.happyclaw.la.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-la-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let clock = LATestClock(Date(timeIntervalSince1970: 1_766_880_000))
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
        store.currentUser = UserPublic(id: "u42", username: "alice", displayName: "Alice", role: "member")
        store.apiClient = store.makeAPIClient(baseURL: try #require(URL(string: serverURL)), sessionToken: "session-tok")
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:main", name: "Secret Workspace", folder: "main", workMode: "multi")]
        store.sessionsByWorkspace["web:main"] = [SessionInfo(id: "s1", name: "Secret Session", status: "idle", createdAt: "2026-12-28T00:00:00Z")]
        defer { try? FileManager.default.removeItem(at: dir) }
        let controller = testPushController(store, directory: dir, driver: driver)
        store.sharedData.pushController = controller
        await store.syncAPNsTokenToServer("abc")
        await controller.startAndReconcile()
        let hash = try #require(controller.accountHash)
        func activity(_ id: String) -> HCFleetExistingActivity {
            .init(activityId: id, accountHash: hash, bindingTag: "tag", fleetInstanceId: id, privacyEpoch: 3)
        }
        controller.discovered(activity("old"))
        controller.tokenChanged(id: "old", token: "a")
        controller.discovered(activity("new"))
        controller.tokenChanged(id: "new", token: "b")
        controller.ended(id: "old")
        await controller.uploadTask?.value
        let bodies = requests.value.compactMap { try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any] }
        let end = try #require(bodies.first { $0["ended"] as? Bool == true })
        #expect(end["activity_id"] as? String == "old" && end["activity_gen"] as? Int == 1)
        #expect(controller.identity?.activityGen == 2 && controller.identity?.activityTokenSeq == 3)
        #expect(controller.identity?.startTokenSeq == 1)
        func frame(_ tag: String) -> FleetSnapshotWireFrame {
            .init(fleetInstanceId: nil, createdPrivacyEpoch: 3, bindingTag: tag, globalHidePreview: false,
                  rev: 1, eventTs: 1, state: "active", contentState: .init(working: 1, redacted: false))
        }
        controller.receive(frame("other"))
        #expect(driver.states.isEmpty)
        controller.receive(frame("tag"))
        #expect(driver.states.first?.redacted == false)
        let timestamps = SystemIntegrationCoordinator.currentFreshnessTimestamps(for: store)
        #expect(timestamps.activityUpdatedAt != nil && timestamps.statusUpdatedAt == nil)
        driver.activities = [activity("new")]
        await session.close(reason: reason).value
        #expect(driver.ended.contains("new"))
        #expect(controller.privacyStore.currentGate() == HCWidgetPrivacyGate())
        let unregister = try #require(requests.value.first { $0.url?.path == "/api/push/apns/unregister" })
        let data = try #require(unregister.httpBody)
        let body = try JSONDecoder().decode([String: String].self, from: data)
        #expect(body["device_token"] == "abc" && body["device_id"] == controller.identity?.deviceId)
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

private final class NoopEventTransport: EventTransport, @unchecked Sendable {
    private final class Connection: EventTransportConnection, @unchecked Sendable {
        let inbox = AsyncStream<EventTransportFrame>.makeStream()
        func open() {}
        func close() { inbox.continuation.finish() }
        func receive() async throws -> EventTransportFrame {
            for await frame in inbox.stream { return frame }
            throw CancellationError()
        }
        func sendText(_ text: String) async throws {}
    }
    func connect(request: URLRequest) -> any EventTransportConnection { Connection() }
}

@MainActor
private final class PushFixture {
    let store: AppStore
    let driver = TestDriver()
    let backing = LATestKeychainBacking()
    let requests = LockedBox<[URLRequest]>([])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let server = "https://push.example.com"
    let transport = StubHTTPTransport()
    static let policy = #"{"ok":true,"session_tag":"tag","privacy_epoch":3,"hide_preview":false,"global_hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#

    init() throws {
        let defaults = try #require(TestDefaults.suite(named: UUID().uuidString))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        store = AppStore(keychain: LATestCredStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            stateCacheDirectory: directory, autoRestore: false, enableWebSocket: false)
        store.serverURLString = server
        store.currentUser = UserPublic(id: "u42", username: "alice", displayName: "Alice", role: "member")
        store.apiClient = store.makeAPIClient(baseURL: try #require(URL(string: server)), sessionToken: "s")
        store.connectionState = .connected(demo: false)
        respond()
    }

    func respond(_ handler: @escaping @Sendable (URLRequest) async throws -> String? = { _ in nil }) {
        let fallback = Self.policy
        transport.handler = { [requests] request in
            requests.withLock { $0.append(request) }
            let body = try await handler(request) ?? fallback
            return StubHTTPTransport.response(for: request, body: body)
        }
    }

    func controller(interactive: Bool = false) -> LiveActivityController {
        let controller = LiveActivityController(store: store, server: server, interactive: interactive,
            identityStore: APNsIdentityStore(server: server, backing: backing), driver: driver,
            privacyStore: HCWidgetPrivacyStore(directory: directory), lockEnabled: false)
        store.sharedData.pushController = controller
        return controller
    }

    func bodies(_ endpoint: String) -> [[String: Any]] {
        requests.value.filter { $0.url?.lastPathComponent == endpoint }.compactMap {
            try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any]
        }
    }

    func activity(_ id: String) -> HCFleetExistingActivity {
        .init(activityId: id, accountHash: store.sharedData.pushController?.accountHash ?? "",
              bindingTag: "tag", fleetInstanceId: id, privacyEpoch: 3)
    }

    func clean() {
        if let ws = store.wsClient {
            store.wsClient = nil
            Task { await ws.disconnect() }
        }
        store.taskScope.cancelAll()
        try? FileManager.default.removeItem(at: directory)
    }
}

extension LiveActivityAndWidgetRefreshTests {
    @Test func prefsConfirmOwnershipOnExistingSocket() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        f.store.wsClient = HappyClawWebSocketClient(
            baseURL: try #require(URL(string: f.server)),
            sessionToken: "s",
            eventTransport: NoopEventTransport()
        )
        #expect(c.wsBoundSessionTag == nil)
        await c.startAndReconcile()
        #expect(c.wsBoundSessionTag == "tag")
        await c.startAndReconcile()
        #expect(f.bodies("prefs").count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func endingWaitsForSuspendedTokenUpload() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        await c.startAndReconcile()
        await c.uploadTask?.value
        let entered = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        let finished = LockedBox(false)
        f.respond { req in
            if req.url?.lastPathComponent == "live-activity" {
                if String(decoding: req.httpBody ?? Data(), as: UTF8.self).contains("push_token") {
                    entered.continuation.finish()
                    for await _ in release.stream {}
                    finished.value = true
                } else {
                    #expect(finished.value)
                }
            }
            return nil
        }
        c.discovered(f.activity("a"))
        c.tokenChanged(id: "a", token: "token")
        for await _ in entered.stream {}
        c.ended(id: "a")
        await c.refresh()
        #expect(f.bodies("live-activity").last?["push_token"] as? String == "token")
        release.continuation.finish()
        await c.uploadTask?.value
        #expect(f.bodies("live-activity").last?["ended"] as? Bool == true)
    }

    @Test func failedUploadsRetryWithNewSequencesAndOriginalGeneration() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        f.respond { req in
            if req.url?.lastPathComponent == "live-activity" { throw URLError(.notConnectedToInternet) }
            return nil
        }
        await c.startAndReconcile()
        c.discovered(f.activity("a"))
        c.tokenChanged(id: "a", token: "old")
        c.tokenChanged(id: "a", token: "latest")
        c.discovered(f.activity("b"))
        c.ended(id: "b")
        await c.uploadTask?.value
        f.respond()
        f.requests.value = []
        await c.startAndReconcile()
        await c.uploadTask?.value
        let retries = f.bodies("live-activity")
        #expect(retries.count == 3 && f.bodies("prefs").isEmpty)
        let start = try #require(retries.first { $0["kind"] as? String == "start_token" })
        #expect(start["op_seq"] as? Int == 2)
        let token = try #require(retries.first { $0["activity_id"] as? String == "a" })
        #expect(token["push_token"] as? String == "latest" && token["activity_gen"] as? Int == 1)
        let end = try #require(retries.first { $0["ended"] as? Bool == true })
        #expect(end["activity_id"] as? String == "b" && end["activity_gen"] as? Int == 2)
        #expect(retries.compactMap { $0["op_seq"] as? Int }.sorted() == [2, 4, 5])
        await c.startAndReconcile()
        await c.uploadTask?.value
        #expect(f.bodies("live-activity").count == 3)
    }

    @Test func staleEmptyFleetNeverReachesPlanner() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        await c.startAndReconcile()
        func receive(_ rev: Int64, _ ts: Int64, _ working: Int, tag: String = "tag") {
            c.receive(.init(fleetInstanceId: nil, createdPrivacyEpoch: 3, bindingTag: tag,
                globalHidePreview: false, rev: rev, eventTs: ts, state: "active",
                contentState: .init(rev: rev, eventTs: ts, working: working, redacted: false)))
        }
        receive(8, 100, 1)
        #expect(f.driver.states.count == 1)
        f.driver.activities = [f.activity("new")]
        let reads = f.driver.activityReads
        f.respond { _ in
            #"{"session_tag":"tag","privacy_epoch":3,"hide_preview":false,"fleet":{"rev":7,"eventTs":101,"working":0}}"#
        }
        await c.refresh()
        receive(8, 99, 0)
        #expect(f.driver.activityReads == reads)
        f.respond { _ in #"{"hide_preview":true,"fleet":{"rev":7,"eventTs":105,"working":0}}"# }
        await c.refresh()
        #expect(f.driver.activityReads == reads)
        f.driver.activities = []
        f.respond { _ in #"{"session_tag":"new","privacy_epoch":1,"hide_preview":true}"# }
        await c.refresh()
        receive(1, 1, 1, tag: "new")
        #expect(f.driver.states.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func coldRegistrationCannotExposePreviewBeforeGlobalPolicy() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        let waiting = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        let ready = AsyncStream.makeStream(of: Void.self)
        f.respond { req in
            switch req.url?.lastPathComponent {
            case "register":
                return #"{"success":true,"session_tag":"tag","privacy_epoch":3,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            case "prefs":
                waiting.continuation.finish()
                for await _ in release.stream {}
            case "fleet": ready.continuation.finish()
            default: break
            }
            return nil
        }
        f.store.wsClient = HappyClawWebSocketClient(
            baseURL: try #require(URL(string: f.server)),
            sessionToken: "s",
            eventTransport: NoopEventTransport()
        )
        await c.syncToken("token")
        #expect(c.wsBoundSessionTag == "tag")
        for await _ in waiting.stream {}
        let gate = try #require(c.privacyStore.currentGate())
        #expect(gate.hidePreview && gate.fullPreviewLeaseUntilMs == nil)
        #expect(!c.canPublishPlaintext())
        release.continuation.finish()
        for await _ in ready.stream {}
        #expect(c.canPublishPlaintext())
    }

    @Test(arguments: [true, false])
    func ownerBumpSurvivesKeychainFailure(relaunch: Bool) async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let original = try #require(f.controller().identity)
        f.backing.inaccessible.value = true
        let failed = f.controller(interactive: true)
        #expect(failed.identity == nil)
        f.backing.inaccessible.value = false
        let recovered = relaunch ? f.controller() : failed
        await recovered.startAndReconcile()
        #expect(recovered.identity?.deviceId == original.deviceId)
        #expect(f.bodies("prefs").first?["owner_epoch"] as? Int == original.ownerEpoch + 1)
        #expect(f.controller().identity?.ownerEpoch == original.ownerEpoch + 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func systemPermissionResyncsPrefsAndStartToken() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        f.driver.activities = [f.activity("active")]
        for enabled in [true, false, false, true] {
            f.driver.enabled = enabled
            await c.startAndReconcile()
            await c.uploadTask?.value
        }
        var ends = f.driver.ends.stream.makeAsyncIterator()
        #expect(await ends.next() == "active")
        #expect(f.bodies("prefs").compactMap { $0["live_activity_enabled"] as? Bool } == [true, false, true])
        #expect(f.bodies("live-activity").compactMap { $0["push_to_start_token"] as? String } == ["start", "", "start"])
    }
}

extension LiveActivityAndWidgetRefreshTests {
    @Test(arguments: [false, true])
    func registrationTransfersOwnershipBeforePrefsAfterRecovery(transientFailure: Bool) async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let original = try #require(f.controller().identity)
        #expect(original.ownerEpoch == 1)
        let owner = LockedBox("session-a")
        let failOnce = LockedBox(transientFailure)
        let policy = PushFixture.policy
        f.transport.handler = { [requests = f.requests] req in
            requests.withLock { $0.append(req) }
            switch req.url?.lastPathComponent {
            case "register":
                let data = try #require(req.httpBody)
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(body["device_id"] as? String == original.deviceId)
                #expect(body["device_token"] as? String == "device-token")
                #expect(body["owner_epoch"] as? Int == 2)
                if failOnce.value {
                    failOnce.value = false
                    throw URLError(.notConnectedToInternet)
                }
                owner.value = "session-b"
                return StubHTTPTransport.response(for: req, body: #"{"success":true,"session_tag":"tag"}"#)
            case "prefs" where owner.value != "session-b":
                return StubHTTPTransport.response(for: req, status: 409, body: #"{"error":"device_session_mismatch"}"#)
            default:
                return StubHTTPTransport.response(for: req, body: policy)
            }
        }
        f.backing.inaccessible.value = true
        let c = f.controller(interactive: true)
        await c.syncToken("device-token")
        #expect(f.requests.value.isEmpty)
        f.backing.inaccessible.value = false
        if transientFailure {
            await c.startAndReconcile()
            #expect(f.bodies("prefs").isEmpty && owner.value == "session-a")
            f.requests.value = []
        }
        await c.startAndReconcile()
        #expect(f.requests.value.prefix(2).compactMap { $0.url?.lastPathComponent } == ["register", "prefs"])
        #expect(f.bodies("prefs").first?["owner_epoch"] as? Int == 2)
        #expect(c.canPublishPlaintext() && f.store.registeredAPNsToken == "device-token")
        await c.startAndReconcile()
        #expect(f.bodies("register").count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func restoredPreviewWaitsForPrefsWithoutInvalidatingRemoteActivity() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let hash = APNsIdentityHashing.accountHash(normalizedServerURL: f.server, userId: "u42")
        let privacy = HCWidgetPrivacyStore(directory: f.directory)
        privacy.write(.init(activeAccountHash: hash, activeSessionTag: "tag", hidePreview: false,
                            fullPreviewLeaseUntilMs: 4_102_444_800_000, minPrivacyEpoch: 1))
        let c = f.controller()
        #expect(c.canPublishPlaintext())
        let release = AsyncStream.makeStream(of: Void.self)
        let applied = AsyncStream.makeStream(of: Void.self)
        f.respond { req in
            switch req.url?.lastPathComponent {
            case "register":
                return #"{"success":true,"session_tag":"tag","privacy_epoch":1,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            case "prefs":
                for await _ in release.stream {}
                return #"{"ok":true,"session_tag":"tag","privacy_epoch":1,"global_hide_preview":false,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            case "fleet":
                applied.continuation.finish()
                return #"{"session_tag":"tag","privacy_epoch":1,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            default: return nil
            }
        }
        await c.syncToken("device-token")
        let waiting = try #require(privacy.currentGate())
        #expect(waiting.hidePreview && waiting.fullPreviewLeaseUntilMs == nil && waiting.minPrivacyEpoch == 1)
        release.continuation.finish()
        for await _ in applied.stream {}
        #expect(c.canPublishPlaintext() && c.gate.minPrivacyEpoch == 1)
        c.discovered(.init(activityId: "remote", accountHash: hash, bindingTag: "tag",
                           fleetInstanceId: "island", privacyEpoch: 1))
        #expect(c.identity?.activityGen == 1 && f.driver.ended.isEmpty)
    }

    @Test func registrationCannotReopenPreviewHiddenByFleet() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        await c.startAndReconcile()
        #expect(c.canPublishPlaintext())
        f.respond { req in
            switch req.url?.lastPathComponent {
            case "fleet": return #"{"session_tag":"tag","privacy_epoch":4,"hide_preview":true}"#
            case "register":
                return #"{"success":true,"session_tag":"tag","privacy_epoch":4,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            case "prefs": throw URLError(.notConnectedToInternet)
            default: return nil
            }
        }
        await c.refresh()
        #expect(c.gate.hidePreview)
        await c.syncToken("rotated")
        #expect(f.store.registeredAPNsToken == "rotated")
        let persisted = try #require(c.privacyStore.currentGate())
        #expect(persisted.hidePreview && persisted.fullPreviewLeaseUntilMs == nil)
        #expect(persisted.minPrivacyEpoch == 4 && !c.canPublishPlaintext())
    }

    @Test(arguments: [false, true])
    func restoredIslandRejectsStaleEmptyFleet(isStale: Bool) async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        f.driver.activities = [.init(activityId: "restored", accountHash: try #require(c.accountHash),
            bindingTag: "tag", fleetInstanceId: "island", privacyEpoch: 3,
            lastRev: 10, lastEventTs: 1000, isStale: isStale)]
        f.respond { req in
            guard req.url?.lastPathComponent == "fleet" else { return nil }
            return #"{"session_tag":"tag","privacy_epoch":3,"hide_preview":false,"fleet":{"rev":5,"eventTs":900,"working":0}}"#
        }
        if isStale {
            await c.refresh() // Fleet establishes the session before prefs on a background wake.
        } else {
            await c.startAndReconcile()
        }
        #expect(f.requests.value.contains { $0.url?.lastPathComponent == "fleet" })
        #expect(c.diagnosticSnapshot.lastReconcileAt == nil)
        c.receive(.init(fleetInstanceId: "island", createdPrivacyEpoch: 3, bindingTag: "tag",
                        globalHidePreview: false, rev: 10, eventTs: 999, state: "idle",
                        contentState: .init(rev: 10, eventTs: 999, working: 0)))
        #expect(c.diagnosticSnapshot.lastReconcileAt == nil && f.driver.ended.isEmpty)
    }

    @Test func appLockTighteningReachesPrefsDespiteFailingTokenRefresh() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        await c.startAndReconcile()
        #expect(c.canPublishPlaintext())
        f.respond { req in
            switch req.url?.lastPathComponent {
            case "register": throw URLError(.notConnectedToInternet)
            case "prefs":
                return #"{"ok":true,"session_tag":"tag","privacy_epoch":4,"global_hide_preview":false,"hide_preview":true,"full_preview_lease_until_ms":null,"live_activity_enabled":false}"#
            default: return nil
            }
        }
        await c.syncToken("refreshed-token")
        #expect(f.store.registeredAPNsToken == nil)
        f.requests.value = []
        c.preferencesChanged(lockEnabled: true)
        await c.startAndReconcile()
        let prefs = try #require(f.bodies("prefs").last)
        #expect(prefs["hide_preview"] as? Bool == true)
        #expect(prefs["live_activity_enabled"] as? Bool == false)
        #expect(!c.canPublishPlaintext() && c.gate.hidePreview)
    }

    @Test func staleFleetStillAppliesRestrictivePrivacyWithoutEndingNewerIsland() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        await c.startAndReconcile()
        #expect(c.canPublishPlaintext())
        f.driver.activities = [.init(activityId: "newer", accountHash: try #require(c.accountHash),
            bindingTag: "tag", fleetInstanceId: "island", privacyEpoch: 3,
            lastRev: 10, lastEventTs: 1000)]
        f.respond { req in
            switch req.url?.lastPathComponent {
            case "fleet":
                return #"{"session_tag":"tag","privacy_epoch":4,"hide_preview":true,"fleet":{"rev":9,"eventTs":900,"working":0,"redacted":true}}"#
            case "register":
                return #"{"success":true,"session_tag":"tag","privacy_epoch":4,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            case "prefs": throw URLError(.notConnectedToInternet)
            default: return nil
            }
        }
        await c.refresh()
        #expect(c.gate.hidePreview && c.gate.fullPreviewLeaseUntilMs == nil && f.driver.ended.isEmpty)
        await c.syncToken("rotated-after-stale-hide")
        let persisted = try #require(c.privacyStore.currentGate())
        #expect(persisted.hidePreview && persisted.fullPreviewLeaseUntilMs == nil && !c.canPublishPlaintext())
    }

    @Test(.timeLimit(.minutes(1)))
    func wsGlobalHideFencesInFlightPrefsWhileGateAlreadyHidden() async throws {
        let f = try PushFixture()
        defer { f.clean() }
        let c = f.controller()
        let blockPrefs = LockedBox(false)
        let prefsStarted = AsyncStream.makeStream(of: Void.self)
        let releasePrefs = AsyncStream.makeStream(of: Void.self)
        f.respond { req in
            switch req.url?.lastPathComponent {
            case "register":
                return #"{"success":true,"session_tag":"tag","privacy_epoch":1,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            case "prefs":
                guard blockPrefs.value else { throw URLError(.notConnectedToInternet) }
                prefsStarted.continuation.finish()
                for await _ in releasePrefs.stream {}
                return #"{"ok":true,"session_tag":"tag","privacy_epoch":1,"global_hide_preview":false,"hide_preview":false,"full_preview_lease_until_ms":4102444800000}"#
            default: return nil
            }
        }
        await c.syncToken("device-token")
        #expect(c.gate.hidePreview && c.gate.activeSessionTag == "tag")
        blockPrefs.value = true
        let reconcile = Task { @MainActor in await c.startAndReconcile() }
        for await _ in prefsStarted.stream {}
        c.receive(.init(fleetInstanceId: "island", createdPrivacyEpoch: 2, bindingTag: "tag",
                        globalHidePreview: true, rev: 5, eventTs: 500, state: "active",
                        contentState: .init(rev: 5, eventTs: 500, working: 1, redacted: true)))
        releasePrefs.continuation.finish()
        await reconcile.value
        let persisted = try #require(c.privacyStore.currentGate())
        #expect(persisted.hidePreview && persisted.fullPreviewLeaseUntilMs == nil && !c.canPublishPlaintext())
        #expect(persisted.minPrivacyEpoch == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func syncTokenSilencesActivationToastWhenServerConfigured() async throws {
        let policy = PushFixture.policy

        let configuredFixture = try PushFixture()
        defer { configuredFixture.clean() }
        let configuredController = configuredFixture.controller()
        configuredFixture.respond { req in
            req.url?.lastPathComponent == "register"
                ? #"{"success":true,"configured":true,"session_tag":"tag"}"#
                : policy
        }
        await configuredController.syncToken("token-configured")
        #expect(configuredFixture.store.registeredAPNsToken == "token-configured")
        #expect(configuredFixture.store.platformToast == nil)

        let unconfiguredFixture = try PushFixture()
        defer { unconfiguredFixture.clean() }
        let unconfiguredController = unconfiguredFixture.controller()
        unconfiguredFixture.respond { req in
            req.url?.lastPathComponent == "register"
                ? #"{"success":true,"configured":false,"session_tag":"tag"}"#
                : policy
        }
        await unconfiguredController.syncToken("token-unconfigured")
        #expect(unconfiguredFixture.store.registeredAPNsToken == "token-unconfigured")
        #expect(unconfiguredFixture.store.platformToast == "令牌已同步，但服务端未配置 APNs 密钥")
    }
}
