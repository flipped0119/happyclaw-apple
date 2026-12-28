import Foundation
import Security
import Testing
@testable import HappyClawKit

private final class InMemoryKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    private func key(for query: [String: Any]) -> String {
        let service = (query[kSecAttrService as String] as? String) ?? ""
        let account = (query[kSecAttrAccount as String] as? String) ?? ""
        return "\(service)|\(account)"
    }

    func add(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            let k = key(for: query)
            if items[k] != nil { return errSecDuplicateItem }
            guard let data = query[kSecValueData as String] as? Data else { return errSecParam }
            items[k] = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            let k = key(for: query)
            guard items[k] != nil else { return errSecItemNotFound }
            guard let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
            items[k] = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        lock.withLock {
            let k = key(for: query)
            guard let data = items[k] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as NSData)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            let k = key(for: query)
            return items.removeValue(forKey: k) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        (nil, errSecUnimplemented)
    }
}

private struct DummyEventConnection: EventTransportConnection {
    func open() async throws {}
    func receive() async throws -> EventTransportFrame { throw CancellationError() }
    func close() {}
}

@Suite("RFC-0002 Live Activity Push, Transport Guards & Extension Caches")
struct LiveActivityPushAndSnapshotV2Tests {
    private let validSecret = String(repeating: "a1", count: 32)
    private let validSecretB = String(repeating: "b2", count: 32)

    @Test("Canonical SHA-256 vectors for accountHash and bindingTag match RFC-0002")
    func canonicalIdentityHashingVectors() {
        #expect(
            APNsIdentityHashing.accountHash(normalizedServerURL: "https://example.com", userId: "u42")
                == "096ef27f70ecc78e"
        )
        #expect(
            APNsIdentityHashing.accountHash(normalizedServerURL: "https://example.com", userId: "  u42 \n")
                == "096ef27f70ecc78e"
        )
        #expect(
            APNsIdentityHashing.bindingTag(for: "11111111-2222-4333-8444-555555555555")
                == "cf4c4732fd3b8f8a"
        )
        let generated = APNsIdentityHashing.generateDeviceSecretHex()
        #expect(APNsIdentityHashing.isValidDeviceSecretHex(generated))
        #expect(!APNsIdentityHashing.isValidDeviceSecretHex(generated.uppercased()))
        #expect(!APNsIdentityHashing.isValidDeviceSecretHex("short"))
    }

    @Test("APNsRegistrationMode transitions: .unresolved queues with 0 requests, .bound sends binding_id, .revoked clears")
    func apnsRegistrationModeStateMachine() async throws {
        let baseURL = try #require(URL(string: "https://claw.example.com"))
        let capturedBodies = LockedBox<[[String: Any]]>([])
        let transport = StubHTTPTransport { req in
            if let body = req.httpBody,
               let dict = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                capturedBodies.withLock { $0.append(dict) }
            }
            return StubHTTPTransport.response(
                for: req,
                body: #"{"success":true,"configured":true,"mode":"direct","registration_id":"reg-bound-99","device_bind_supported":true}"#
            )
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)

        // 1. .unresolved never blocks and issues 0 requests; newer token replaces older queued token.
        let r1 = await client.registerAPNsDeviceToken("tok_old", platform: "ios")
        let r2 = await client.registerAPNsDeviceToken("tok_latest", platform: "ios")
        #expect(r1.deferredPendingModeResolution && r2.deferredPendingModeResolution)
        #expect(capturedBodies.value.isEmpty)
        #expect(await client.pendingOrdinaryAPNsRegistration()?.deviceTokenHex == "tok_latest")

        // 2. .bound flushes latest token with device_id, device_secret, binding_id.
        let identity = APNsDeviceIdentity(
            deviceId: "dev-1",
            deviceSecret: validSecret,
            bindingId: "11111111-2222-4333-8444-555555555555",
            bindingTag: "cf4c4732fd3b8f8a",
            accountHash: "096ef27f70ecc78e",
            bindingEpoch: 1,
            serverGeneration: 1
        )
        let flushed = await client.setAPNsRegistrationModeAndFlushPending(.bound(identity))
        #expect(flushed?.serverAccepted == true)
        #expect(flushed?.registrationId == "reg-bound-99")
        #expect(capturedBodies.value.count == 1)
        let sent = try #require(capturedBodies.value.first)
        #expect(sent["device_token"] as? String == "tok_latest")
        #expect(sent["device_id"] as? String == "dev-1")
        #expect(sent["device_secret"] as? String == validSecret)
        #expect(sent["binding_id"] as? String == "11111111-2222-4333-8444-555555555555")

        // 3. .revoked clears any pending token and refuses new network calls.
        await client.setAPNsRegistrationMode(.unresolved)
        _ = await client.registerAPNsDeviceToken("tok_should_drop", platform: "ios")
        await client.setAPNsRegistrationMode(.revoked)
        #expect(await client.pendingOrdinaryAPNsRegistration() == nil)
        let revokedResult = await client.registerAPNsDeviceToken("tok_after_revoke", platform: "ios")
        #expect(!revokedResult.serverAccepted)
        #expect(!revokedResult.deferredPendingModeResolution)
        #expect(capturedBodies.value.count == 1)
    }

    @Test("DeviceSecretRedirectPolicy blocks 301/302/303/307/308 cross-origin, HTTPS->HTTP downgrade, and basePath escape", arguments: [301, 302, 303, 307, 308])
    func deviceSecretRedirectPolicyBlocksDangerousRedirects(statusCode: Int) throws {
        let authorizedBase = try #require(URL(string: "https://claw.example.com/hc"))
        let origURL = try #require(URL(string: "https://claw.example.com/hc/api/push/apns/live-activity/snapshot"))

        var headerReq = URLRequest(url: origURL)
        headerReq.setValue(validSecret, forHTTPHeaderField: "X-HC-Device-Secret")

        var bodyReq = URLRequest(url: origURL)
        bodyReq.httpMethod = "POST"
        bodyReq.httpBody = Data(#"{"device_id":"d1","device_secret":"\#(validSecret)"}"#.utf8)

        let resp = try #require(HTTPURLResponse(url: origURL, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil))

        // Cross-origin host blocked for both header and body secrets.
        let evilHost = URLRequest(url: try #require(URL(string: "https://evil.example.com/hc/api/push/apns/snapshot")))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: evilHost, authorizedBaseURL: authorizedBase))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: bodyReq, response: resp, newRequest: evilHost, authorizedBaseURL: authorizedBase))

        // HTTPS -> HTTP downgrade blocked.
        let downgrade = URLRequest(url: try #require(URL(string: "http://claw.example.com/hc/api/push/apns/snapshot")))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: downgrade, authorizedBaseURL: authorizedBase))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: bodyReq, response: resp, newRequest: downgrade, authorizedBaseURL: authorizedBase))

        // Same-origin port mismatch blocked.
        let otherPort = URLRequest(url: try #require(URL(string: "https://claw.example.com:8443/hc/api/push/apns/snapshot")))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: otherPort, authorizedBaseURL: authorizedBase))

        // Same-origin escaping authorized basePath blocked.
        let outsideBasePath = URLRequest(url: try #require(URL(string: "https://claw.example.com/other-app/api/push/apns/snapshot")))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: outsideBasePath, authorizedBaseURL: authorizedBase))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: bodyReq, response: resp, newRequest: outsideBasePath, authorizedBaseURL: authorizedBase))

        // Path traversal escape (`..` and `%2e%2e`) blocked.
        let traversal = URLRequest(url: try #require(URL(string: "https://claw.example.com/hc/../secret")))
        let encodedTraversal = URLRequest(url: try #require(URL(string: "https://claw.example.com/hc/%2e%2e/secret")))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: traversal, authorizedBaseURL: authorizedBase))
        #expect(!HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: encodedTraversal, authorizedBaseURL: authorizedBase))

        // Same-origin within authorized basePath (with default port 443 normalized) allowed.
        let safeTarget = URLRequest(url: try #require(URL(string: "https://claw.example.com:443/hc/api/push/apns/v2/snapshot")))
        #expect(HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: headerReq, response: resp, newRequest: safeTarget, authorizedBaseURL: authorizedBase))

        // Non-secret normal request unaffected.
        let normalReq = URLRequest(url: origURL)
        #expect(HCDeviceSecretRedirectPolicy.shouldAllowRedirect(originalRequest: normalReq, response: resp, newRequest: evilHost, authorizedBaseURL: authorizedBase))

        // WebSocket handshake cross-origin redirect blocked.
        var wsOrig = URLRequest(url: try #require(URL(string: "wss://claw.example.com/hc/ws")))
        wsOrig.setValue(validSecret, forHTTPHeaderField: "X-HC-Device-Secret")
        let wsEvil = URLRequest(url: try #require(URL(string: "wss://attacker.example.com/hc/ws")))
        #expect(!URLSessionWebSocketTransport.shouldAllowWebSocketHandshakeRedirect(originalRequest: wsOrig, response: resp, newRequest: wsEvil, authorizedBaseURL: authorizedBase))
    }

    @Test("DeviceBoundEventTransport enforces session generation isolation and https<->wss / basePath normalization")
    func deviceBoundEventTransportIsolation() throws {
        let baseURL = try #require(URL(string: "https://claw.example.com/app"))
        let captured = LockedBox<[URLRequest]>([])
        let baseTransport = ClosureEventTransport { req in
            captured.withLock { $0.append(req) }
            return DummyEventConnection()
        }

        let provider = MutableDeviceBindingSnapshotProvider(initialGeneration: 1)
        let snapshotA = DeviceBindingTransportSnapshot(
            sessionGeneration: 1,
            authorizedBaseURL: baseURL,
            deviceId: "dev-a",
            deviceSecret: validSecret,
            bindingId: "bind-a"
        )
        #expect(provider.install(snapshotA))

        let transportA = DeviceBoundEventTransport(
            base: baseTransport,
            provider: provider,
            expectedSessionGeneration: 1,
            authorizedBaseURL: baseURL
        )

        // Matching wss:// with normalized default port 443 and /app/ws receives headers.
        let wsReq = URLRequest(url: try #require(URL(string: "wss://claw.example.com:443/app/ws")))
        _ = transportA.connect(request: wsReq)
        let sent1 = try #require(captured.value.last)
        #expect(sent1.value(forHTTPHeaderField: "X-HC-Device-Id") == "dev-a")
        #expect(sent1.value(forHTTPHeaderField: "X-HC-Device-Secret") == validSecret)
        #expect(sent1.value(forHTTPHeaderField: "X-HC-Binding-Id") == "bind-a")
        // Decorated WS request carries authorizedBaseURL property so same-origin out-of-basePath redirect is also blocked.
        let sent1URL = try #require(sent1.url)
        let redirectResp = try #require(HTTPURLResponse(url: sent1URL, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: nil))
        let outOfBaseWS = URLRequest(url: try #require(URL(string: "wss://claw.example.com/other/ws")))
        #expect(!URLSessionWebSocketTransport.shouldAllowWebSocketHandshakeRedirect(originalRequest: sent1, response: redirectResp, newRequest: outOfBaseWS))

        // Out-of-basePath or protocol downgrade strips headers.
        var outsideReq = URLRequest(url: try #require(URL(string: "wss://claw.example.com/other/ws")))
        outsideReq.setValue("stale", forHTTPHeaderField: "X-HC-Device-Secret")
        _ = transportA.connect(request: outsideReq)
        let sentOutside = try #require(captured.value.last)
        #expect(sentOutside.value(forHTTPHeaderField: "X-HC-Device-Secret") == nil)

        let downgradeReq = URLRequest(url: try #require(URL(string: "ws://claw.example.com/app/ws")))
        _ = transportA.connect(request: downgradeReq)
        let sentDowngrade = try #require(captured.value.last)
        #expect(sentDowngrade.value(forHTTPHeaderField: "X-HC-Device-Secret") == nil)

        // Same-origin A -> B account switch advances generation: old transportA MUST NOT attach B's headers!
        let nextGen = provider.advanceGeneration()
        #expect(nextGen == 2)
        #expect(provider.install(DeviceBindingTransportSnapshot(
            sessionGeneration: 2,
            authorizedBaseURL: baseURL,
            deviceId: "dev-b",
            deviceSecret: validSecretB,
            bindingId: "bind-b"
        )))
        _ = transportA.connect(request: wsReq)
        let staleConnect = try #require(captured.value.last)
        #expect(staleConnect.value(forHTTPHeaderField: "X-HC-Device-Id") == nil)
        #expect(staleConnect.value(forHTTPHeaderField: "X-HC-Device-Secret") == nil)
        #expect(staleConnect.value(forHTTPHeaderField: "X-HC-Binding-Id") == nil)

        // New transportB bound to generation 2 receives B's credentials.
        let transportB = DeviceBoundEventTransport(
            base: baseTransport,
            provider: provider,
            expectedSessionGeneration: 2,
            authorizedBaseURL: baseURL
        )
        _ = transportB.connect(request: wsReq)
        let freshConnect = try #require(captured.value.last)
        #expect(freshConnect.value(forHTTPHeaderField: "X-HC-Device-Id") == "dev-b")
        #expect(freshConnect.value(forHTTPHeaderField: "X-HC-Binding-Id") == "bind-b")
    }

    @Test("FleetWebSocketFrame decodes WS camelCase, REST snake_case, and fail-closed globalHidePreview")
    func fleetWebSocketFrameParsing() throws {
        let rawWS = """
        {"type":"fleet_snapshot","fleetInstanceId":"f1a2b3c4d5e60718","createdPrivacyEpoch":3,"bindingTag":"cf4c4732fd3b8f8a","globalHidePreview":false,"rev":42,"eventTs":1766880000,"state":"active","contentState":{"done":1,"eventTs":1766880000,"failed":0,"items":[],"needsYou":0,"redacted":false,"rev":42,"v":2,"working":2}}
        """
        let event = try #require(HappyClawWebSocketClient.parseFrame(rawWS))
        guard case let .fleetSnapshot(frame) = event else {
            Issue.record("Expected .fleetSnapshot event")
            return
        }
        #expect(frame.fleetInstanceId == "f1a2b3c4d5e60718")
        #expect(frame.createdPrivacyEpoch == 3)
        #expect(frame.bindingTag == "cf4c4732fd3b8f8a")
        #expect(frame.globalHidePreview == false)
        #expect(frame.rev == 42)
        #expect(frame.contentState.redacted == false)
        #expect(frame.contentState.working == 2)

        // Omitted globalHidePreview and redacted fail closed to true.
        let minimalSnake = """
        {"type":"fleet_snapshot","fleet_instance_id":"abcd1234abcd1234","binding_tag":"cf4c4732fd3b8f8a","state":"active","content_state":{"v":2,"rev":5,"eventTs":1766880010}}
        """
        let fallbackEvent = try #require(HappyClawWebSocketClient.parseFrame(minimalSnake))
        guard case let .fleetSnapshot(snakeFrame) = fallbackEvent else {
            Issue.record("Expected .fleetSnapshot from snake_case payload")
            return
        }
        #expect(snakeFrame.globalHidePreview == true)
        #expect(snakeFrame.contentState.redacted == true)
    }

    @Test("APNsBindingKeychainStore isolates records per server URL and scopes ordinary registration IDs")
    func bindingKeychainStorePerServerIsolation() throws {
        let backing = InMemoryKeychainBacking()
        let store = APNsBindingKeychainStore(backing: backing)

        var recA = APNsPersistedBindingRecord(
            normalizedServerURL: "https://a.example.com",
            deviceId: "dev-a",
            deviceSecret: validSecret,
            bindingEpoch: 2,
            userId: "u1",
            accountHash: "096ef27f70ecc78e",
            bindingId: "bind-a",
            bindingTag: "cf4c4732fd3b8f8a",
            serverGeneration: 1,
            minAllowedPrivacyEpoch: 4
        )
        recA.setOrdinaryRegistrationId("reg-a-1", bindingId: "bind-a", token: "tok1")
        try store.save(recA)

        let recB = APNsPersistedBindingRecord(
            normalizedServerURL: "https://b.example.com",
            deviceId: "dev-b",
            deviceSecret: validSecretB,
            bindingEpoch: 1,
            minAllowedPrivacyEpoch: 1
        )
        try store.save(recB)

        let loadedA = try #require(store.load(forNormalizedServerURL: "https://a.example.com"))
        let loadedB = try #require(store.load(forNormalizedServerURL: "https://b.example.com"))
        #expect(loadedA.deviceId == "dev-a")
        #expect(loadedA.minAllowedPrivacyEpoch == 4)
        #expect(loadedA.ordinaryRegistrationId(bindingId: "bind-a", token: "tok1") == "reg-a-1")
        #expect(loadedA.ordinaryRegistrationId(bindingId: "bind-other", token: "tok1") == nil)
        #expect(loadedB.deviceId == "dev-b")

        store.clear(forNormalizedServerURL: "https://a.example.com")
        #expect(store.load(forNormalizedServerURL: "https://a.example.com") == nil)
        #expect(store.load(forNormalizedServerURL: "https://b.example.com")?.deviceId == "dev-b")
    }

    @Test("WidgetExtensionCaches: 7-point Live Activity gate, 5-point snapshot gate, 128 FIFO eviction, rollback & ENOSPC unlink")
    func privacyGateAndAvatarCaches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let avatarCache = HCFleetAvatarLookCache(directory: dir)
        let nowMs: Int64 = 1_766_880_000_000

        // Missing file fails closed.
        #expect(gateCache.currentGate() == nil)
        #expect(!gateCache.allowsLiveActivityPlaintext(
            contentRedacted: false,
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            fleetInstanceId: "f1a2b3c4d5e60718",
            privacyEpoch: 2,
            nowMs: nowMs
        ))

        // Full 128 revoked 16-hex IDs + 129th FIFO eviction stays well within 4 KiB (RFC target ~2721 B).
        let ids129 = (0..<129).map { String(format: "%016x", $0 + 1) }
        let gate129 = HCFleetLocalPrivacyGate(
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            privacyGeneration: 5,
            minAllowedPrivacyEpoch: 3,
            redacted: false,
            allowedFleetInstanceIds: ["f1a2b3c4d5e60718"],
            revokedFleetInstanceIds: ids129,
            leaseExpiresAtMs: nowMs + 900_000,
            updatedAtMs: nowMs - 1_000
        )
        #expect(gate129.revokedFleetInstanceIds.count == 128)
        #expect(!gate129.revokedFleetInstanceIds.contains(ids129[0]))
        #expect(gate129.revokedFleetInstanceIds.first == ids129[1])
        #expect(gate129.revokedFleetInstanceIds.last == ids129[128])

        try gateCache.write(gate129)
        let rawGateData = try Data(contentsOf: dir.appendingPathComponent(HCFleetLocalPrivacyGate.fileName))
        #expect(rawGateData.count <= HCFleetLocalPrivacyGate.maxFileBytes)
        #expect(rawGateData.count < 3_000)

        // All 7 Live Activity checks pass when valid.
        #expect(gateCache.allowsLiveActivityPlaintext(
            contentRedacted: false,
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            fleetInstanceId: "f1a2b3c4d5e60718",
            privacyEpoch: 3,
            nowMs: nowMs
        ))

        // Violate each of the 7 rules individually:
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: true, accountHash: "096ef27f70ecc78e", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: "f1a2b3c4d5e60718", privacyEpoch: 3, nowMs: nowMs))
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "wrong", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: "f1a2b3c4d5e60718", privacyEpoch: 3, nowMs: nowMs))
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "096ef27f70ecc78e", bindingTag: "wrong", fleetInstanceId: "f1a2b3c4d5e60718", privacyEpoch: 3, nowMs: nowMs))
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "096ef27f70ecc78e", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: "f1a2b3c4d5e60718", privacyEpoch: 2, nowMs: nowMs))
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "096ef27f70ecc78e", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: "unlisted", privacyEpoch: 3, nowMs: nowMs))
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "096ef27f70ecc78e", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: ids129[10], privacyEpoch: 3, nowMs: nowMs))
        // Expired lease & wall-clock rollback (`nowMs < updatedAtMs`) both fail closed.
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "096ef27f70ecc78e", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: "f1a2b3c4d5e60718", privacyEpoch: 3, nowMs: nowMs + 900_000))
        #expect(!gateCache.allowsLiveActivityPlaintext(contentRedacted: false, accountHash: "096ef27f70ecc78e", bindingTag: "cf4c4732fd3b8f8a", fleetInstanceId: "f1a2b3c4d5e60718", privacyEpoch: 3, nowMs: nowMs - 3_600_000))

        // 5-point snapshot gate verification.
        let matchingSnapshot = HCSystemSnapshot(
            content: HCSystemSnapshotContent(
                accountHash: "096ef27f70ecc78e",
                bindingTag: "cf4c4732fd3b8f8a",
                privacyGeneration: 5,
                connectionStatus: .connected,
                running: 1,
                pending: 0,
                redactionState: .none
            )
        )
        #expect(gateCache.allowsSnapshotPlaintext(matchingSnapshot, nowMs: nowMs))
        let wrongGenSnapshot = HCSystemSnapshot(
            content: HCSystemSnapshotContent(
                accountHash: "096ef27f70ecc78e",
                bindingTag: "cf4c4732fd3b8f8a",
                privacyGeneration: 4,
                connectionStatus: .connected,
                redactionState: .none
            )
        )
        #expect(!gateCache.allowsSnapshotPlaintext(wrongGenSnapshot, nowMs: nowMs))

        // Avatar look cache round-trip & path traversal rejection.
        let look = HCFleetWireAvatarLook(style: "orb", accent: "#FF6B35", scheme: "dark")
        try avatarCache.write(look, forAccountHash: "096ef27f70ecc78e")
        #expect(avatarCache.look(forAccountHash: "096ef27f70ecc78e") == look)
        #expect(avatarCache.look(forAccountHash: "../etc/passwd") == nil)

        // Cross-process stat update detection: overwrite gate to redacted without touching cache directly.
        let tightened = HCFleetLocalPrivacyGate(
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            privacyGeneration: 6,
            minAllowedPrivacyEpoch: 4,
            redacted: true,
            allowedFleetInstanceIds: [],
            revokedFleetInstanceIds: ["f1a2b3c4d5e60718"],
            leaseExpiresAtMs: 0,
            updatedAtMs: nowMs + 10
        )
        let tightenedBytes = try JSONEncoder().encode(tightened)
        try tightenedBytes.write(to: dir.appendingPathComponent(HCFleetLocalPrivacyGate.fileName), options: .atomic)
        #expect(gateCache.currentGate()?.redacted == true)
        #expect(!gateCache.allowsSnapshotPlaintext(matchingSnapshot, nowMs: nowMs + 10))

        // Oversized (> 4 KiB) gate fails closed.
        let hugeGate = Data(repeating: 0x20, count: HCFleetLocalPrivacyGate.maxFileBytes + 1)
        try hugeGate.write(to: dir.appendingPathComponent(HCFleetLocalPrivacyGate.fileName), options: .atomic)
        #expect(gateCache.currentGate() == nil)

        // ENOSPC fallback unlink removes gate, snapshot, and avatar look files.
        try HCSystemSnapshotStore(directory: dir).write(matchingSnapshot)
        gateCache.unlinkAllSensitiveFiles()
        #expect(gateCache.currentGate() == nil)
        #expect(HCSystemSnapshotStore(directory: dir).readForDisplay() == nil)
        #expect(avatarCache.look(forAccountHash: "096ef27f70ecc78e") == nil)
    }

    @Test("LiveActivityPushAPI and WorkflowAPI notification-action serialize exact wire fields")
    func liveActivityAndNotificationActionEndpoints() async throws {
        let baseURL = try #require(URL(string: "https://claw.example.com"))
        let transport = StubHTTPTransport { req in
            let path = req.url?.path ?? ""
            switch (req.httpMethod ?? "GET", path) {
            case ("GET", "/api/push/apns/live-activity/snapshot"):
                #expect(req.value(forHTTPHeaderField: "X-HC-Device-Secret") == self.validSecret)
                #expect(req.url?.query?.contains("device_id=d1") == true)
                #expect(req.url?.query?.contains("binding_id=b1") == true)
                return StubHTTPTransport.response(for: req, body: """
                    {"fleet_instance_id":null,"created_privacy_epoch":null,"binding_tag":"cf4c4732fd3b8f8a","policy_privacy_epoch":1,"rev":0,"event_ts":0,"row_version":0,"binding_token_revision":0,"state":"idle","content_state":{"v":2,"rev":0,"eventTs":0,"needsYou":0,"working":0,"failed":0,"done":0,"redacted":true,"items":[]}}
                    """)
            case ("DELETE", "/api/push/apns/live-activity/token"):
                let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
                #expect(body?["scope"] as? String == "activity")
                #expect(body?["reason"] as? String == "claim_aborted")
                #expect(body?["expected_row_version"] as? Int == 2)
                return StubHTTPTransport.response(for: req, body: #"{"success":true,"removed":0,"binding_token_revision":3}"#)
            case ("POST", "/api/work-items/wi-42/notification-action"):
                let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
                #expect(body?["action"] as? String == "approve")
                #expect(body?["expected_version"] as? Int == 7)
                #expect(body?["approval_token"] as? String == "claims.sig")
                return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
            default:
                return StubHTTPTransport.response(for: req, status: 404, body: "{}")
            }
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)

        let snap = try await client.fetchLiveActivitySnapshot(deviceId: "d1", bindingId: "b1", deviceSecret: validSecret)
        #expect(snap.state == "idle")
        #expect(snap.rowVersion == 0)

        let del = try await client.deleteLiveActivityToken(
            .activityClaimAborted(
                deviceId: "d1",
                deviceSecret: validSecret,
                bindingId: "b1",
                fleetInstanceId: "f1a2b3c4d5e60718",
                startAttemptId: "000000000000",
                expectedRowVersion: 2
            )
        )
        #expect(del.success && del.bindingTokenRevision == 3)

        let act = try await client.actOnWorkItemFromNotification(
            id: "wi-42",
            request: WorkItemNotificationActionRequest(
                action: .approve,
                expectedVersion: 7,
                deviceId: "d1",
                bindingId: "b1",
                accountHash: "096ef27f70ecc78e",
                approvalToken: "claims.sig"
            )
        )
        #expect(act.success)
    }

    @Test("URLSessionHTTPTransport with nil redirectDelegate isolates per-request delegates without cross-task error theft")
    func urlSessionHTTPTransportIsolatesPerRequestRedirectDelegateUnderConcurrency() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let baseURL = try #require(URL(string: "https://claw.example.com"))
        let transport = URLSessionHTTPTransport(
            session: session,
            authorizedBaseURL: baseURL,
            redirectDelegate: nil
        )

        var secretReq = URLRequest(url: baseURL.appendingPathComponent("api/redirect-secret"))
        secretReq.setValue(validSecret, forHTTPHeaderField: HCDeviceSecretRedirectPolicy.deviceSecretHeader)
        let okReq = URLRequest(url: baseURL.appendingPathComponent("api/groups"))

        let delegateA = try #require(transport.makeRedirectDelegate(for: secretReq))
        let delegateB = try #require(transport.makeRedirectDelegate(for: okReq))
        #expect(delegateA !== delegateB)

        // Simulate Request A hitting a blocked cross-origin redirect while Request B runs concurrently.
        let taskA = session.dataTask(with: secretReq)
        defer { taskA.cancel() }
        let secretURL = try #require(secretReq.url)
        let redirectResponse = try #require(HTTPURLResponse(
            url: secretURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://evil.example.com/steal"]
        ))
        let evilReq = URLRequest(url: try #require(URL(string: "https://evil.example.com/steal")))
        let allowedRequest = await withCheckedContinuation { cont in
            delegateA.urlSession(
                session,
                task: taskA,
                willPerformHTTPRedirection: redirectResponse,
                newRequest: evilReq
            ) { resolved in
                cont.resume(returning: resolved)
            }
        }
        #expect(allowedRequest == nil)

        // Concurrent Request B MUST NOT steal Request A's blocked error.
        #expect(delegateB.consumeLatestBlockedError() == nil)
        // Request A MUST still observe its own DeviceSecretRedirectError.
        let blockedA = delegateA.consumeLatestBlockedError()
        #expect(blockedA == .crossOriginOrUnauthorizedRedirect(statusCode: 302, targetURL: "https://evil.example.com/steal"))
    }

    @Test("HappyClawAPIClient records bound ordinary APNs registration_id for post-activation registrations")
    func postActivationBoundOrdinaryAPNsRecordsRegistrationId() async throws {
        let baseURL = try #require(URL(string: "https://claw.example.com"))
        let transport = StubHTTPTransport { req in
            StubHTTPTransport.response(
                for: req,
                body: #"{"success":true,"configured":true,"mode":"direct","registration_id":"reg-post-42"}"#
            )
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        let identity = APNsDeviceIdentity(
            deviceId: "dev-1",
            deviceSecret: validSecret,
            bindingId: "bind-post-1",
            bindingTag: APNsIdentityHashing.bindingTag(for: "bind-post-1"),
            accountHash: APNsIdentityHashing.accountHash(normalizedServerURL: "https://claw.example.com", userId: "u1"),
            bindingEpoch: 1,
            serverGeneration: 1
        )
        let callbackBox = LockedBox<[(String, String, String)]>([])
        await client.setBoundOrdinaryAPNsRegisteredHandler { bindingId, token, regId in
            callbackBox.withLock { $0.append((bindingId, token, regId)) }
        }
        _ = await client.setAPNsRegistrationModeAndFlushPending(.bound(identity))

        let tokenHex = String(repeating: "ab", count: 32)
        let result = await client.registerAPNsDeviceToken(tokenHex, bundleId: "io.happyclaw", environment: "production")
        #expect(result.serverAccepted)
        #expect(result.registrationId == "reg-post-42")
        let recorded = await client.boundOrdinaryAPNsRegistrationIds(forBindingId: "bind-post-1")
        #expect(recorded[tokenHex] == "reg-post-42")
        let callbacks = callbackBox.withLock { $0 }
        #expect(callbacks.count == 1)
        #expect(callbacks.first?.0 == "bind-post-1")
        #expect(callbacks.first?.1 == tokenHex)
        #expect(callbacks.first?.2 == "reg-post-42")
    }

    @Test("HappyClawAPIClient retains pending ordinary APNs token on transient 500 failure and re-registers on controlled rebind")
    func pendingOrdinaryAPNsTokenRetainedOnTransientFailureAndReRegisteredAfterControlledRebind() async throws {
        let baseURL = try #require(URL(string: "https://claw.example.com"))
        let failFirst = LockedBox<Bool>(true)
        let seenBindingIds = LockedBox<[String]>([])
        let transport = StubHTTPTransport { req in
            if let body = req.httpBody,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let bid = json["binding_id"] as? String {
                seenBindingIds.withLock { $0.append(bid) }
            }
            if failFirst.withLock({ let was = $0; $0 = false; return was }) {
                return StubHTTPTransport.response(for: req, status: 500, body: #"{"error":"temp"}"#)
            }
            return StubHTTPTransport.response(
                for: req,
                body: #"{"success":true,"configured":true,"mode":"direct","registration_id":"reg-retry-ok"}"#
            )
        }
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        let tokenHex = String(repeating: "ef", count: 32)
        // Queue while unresolved.
        let deferred = await client.registerAPNsDeviceToken(tokenHex, bundleId: "io.happyclaw", environment: "production")
        #expect(deferred.deferredPendingModeResolution)

        let id1 = APNsDeviceIdentity(
            deviceId: "dev-1", deviceSecret: validSecret, bindingId: "bind-epoch-1",
            bindingTag: APNsIdentityHashing.bindingTag(for: "bind-epoch-1"),
            accountHash: APNsIdentityHashing.accountHash(normalizedServerURL: "https://claw.example.com", userId: "u1"),
            bindingEpoch: 1, serverGeneration: 1
        )
        // First flush hits 500: pending token MUST be retained for subsequent retry.
        let firstAttempt = await client.setAPNsRegistrationModeAndFlushPending(.bound(id1))
        #expect(firstAttempt?.serverAccepted == false)
        #expect(await client.pendingOrdinaryAPNsRegistration()?.deviceTokenHex == tokenHex)

        // Retry succeeds.
        let secondAttempt = await client.setAPNsRegistrationModeAndFlushPending(.bound(id1))
        #expect(secondAttempt?.serverAccepted == true)
        #expect(await client.pendingOrdinaryAPNsRegistration() == nil)

        // Controlled rebind to id2: reRegisterLastOrdinaryAPNsTokenIfAvailable submits under bind-epoch-2.
        let id2 = APNsDeviceIdentity(
            deviceId: "dev-1", deviceSecret: validSecret, bindingId: "bind-epoch-2",
            bindingTag: APNsIdentityHashing.bindingTag(for: "bind-epoch-2"),
            accountHash: id1.accountHash, bindingEpoch: 2, serverGeneration: 1
        )
        await client.setAPNsRegistrationMode(.bound(id2))
        let rebindReg = await client.reRegisterLastOrdinaryAPNsTokenIfAvailable()
        #expect(rebindReg?.serverAccepted == true)
        #expect(seenBindingIds.withLock { $0 } == ["bind-epoch-1", "bind-epoch-1", "bind-epoch-2"])
    }

    @Test("allowsSnapshotPlaintextForRender allows live entry after gate rewrite, fails closed on rollback and future lease expiry")
    func allowsSnapshotPlaintextForRenderHandlesGateRewriteAfterEntryDateAndRollbackAndFutureExpiry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-render-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let gateCache = HCFleetLocalPrivacyGateCache(directory: dir)
        let entryDate = Date(timeIntervalSince1970: 1_766_881_000.5)
        let gateUpdatedAtMs: Int64 = 1_766_881_005_000 // Gate rewritten 4.5s AFTER entryDate (e.g. LA start)
        let gateLeaseUntilMs: Int64 = 1_766_881_900_000
        let gate = HCFleetLocalPrivacyGate(
            accountHash: "096ef27f70ecc78e",
            bindingTag: "cf4c4732fd3b8f8a",
            privacyGeneration: 2,
            minAllowedPrivacyEpoch: 1,
            redacted: false,
            allowedFleetInstanceIds: [],
            revokedFleetInstanceIds: [],
            leaseExpiresAtMs: gateLeaseUntilMs,
            updatedAtMs: gateUpdatedAtMs
        )
        try gateCache.write(gate)

        let snapshot = HCSystemSnapshot(
            content: HCSystemSnapshotContent(
                accountHash: "096ef27f70ecc78e",
                bindingTag: "cf4c4732fd3b8f8a",
                privacyGeneration: 2,
                connectionStatus: .connected,
                running: 1,
                pending: 0,
                redactionState: .none
            )
        )

        // (a) entryDate < gate.updatedAtMs <= now < gate.leaseExpiresAtMs -> MUST allow plaintext!
        let nowLive = Date(timeIntervalSince1970: 1_766_881_006)
        #expect(gateCache.allowsSnapshotPlaintextForRender(snapshot, entryDate: entryDate, entryIsRedacted: false, now: nowLive))

        // (b) Wall-clock rollback (now < gate.updatedAtMs) -> MUST fail closed!
        let nowRolledBack = Date(timeIntervalSince1970: 1_766_881_002)
        #expect(!gateCache.allowsSnapshotPlaintextForRender(snapshot, entryDate: entryDate, entryIsRedacted: false, now: nowRolledBack))

        // (c) Future timeline entry scheduled at/after gate.leaseExpiresAtMs -> MUST fail closed!
        let futureExpiredEntry = Date(timeIntervalSince1970: 1_766_881_900)
        #expect(!gateCache.allowsSnapshotPlaintextForRender(snapshot, entryDate: futureExpiredEntry, entryIsRedacted: false, now: nowLive))

        // (d) entryIsRedacted == true -> always false.
        #expect(!gateCache.allowsSnapshotPlaintextForRender(snapshot, entryDate: entryDate, entryIsRedacted: true, now: nowLive))

        // (e) APNsPersistedBindingRecord backward-compatible Codable decoding with minimal legacy payload.
        let minimalJSON = Data(#"{"normalizedServerURL":"https://legacy.example.com"}"#.utf8)
        let decoded = try JSONDecoder().decode(APNsPersistedBindingRecord.self, from: minimalJSON)
        #expect(decoded.normalizedServerURL == "https://legacy.example.com")
        #expect(decoded.bindingEpoch == 1)
        #expect(decoded.minAllowedPrivacyEpoch == 1)
        #expect(decoded.ordinaryRegistrationIdsByScopeKey.isEmpty)
    }
}
