import Foundation
import Security
import Testing
@testable import HappyClawKit

private final class InMemoryKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    var failAdd = false

    private func key(for query: [String: Any]) -> String {
        let service = (query[kSecAttrService as String] as? String) ?? ""
        let account = (query[kSecAttrAccount as String] as? String) ?? ""
        return "\(service)|\(account)"
    }

    func add(_ query: [String: Any]) -> OSStatus {
        if failAdd { return errSecNotAvailable }
        return lock.withLock {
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

struct LiveActivityPushAndSnapshotV2Tests {
    @MainActor @Test(arguments: [0, 42])
    func migration(epoch: Int) throws {
        let server = "https://example.com"
        let backing = InMemoryKeychainBacking()
        let store = APNsIdentityStore(server: server, backing: backing)
        let data = Data("""
        {"deviceId":"old","bindingEpoch":\(epoch),"confirmedPolicySummary":{"policy_revision":7},
         "startTokenOpSeq":11,"reconciliationGen":12,"tokenOpSeqByActivityId":{"a":2,"b":40}}
        """.utf8)
        let key: [String: Any] = [
            kSecAttrService as String: "io.happyclaw.apns.device-binding",
            kSecAttrAccount as String: "apns.binding." + APNsIdentityHashing.sha256PrefixHex(server, byteCount: 16),
            kSecValueData as String: data
        ]
        #expect(backing.add(key) == errSecSuccess)
        backing.failAdd = true
        #expect(throws: (any Error).self) { try store.load(interactive: false) }
        #expect(backing.copyMatching(key).0 == errSecSuccess)
        backing.failAdd = false
        let id = try store.load(interactive: false)
        #expect(id.deviceId == "old" && id.ownerEpoch == max(1, epoch))
        #expect(id.prefsRev == 7 && id.startTokenSeq == 11 && id.activityGen == 12 && id.activityTokenSeq == 40)
        #expect(backing.copyMatching(key).0 == errSecItemNotFound)
        #expect(try store.load(interactive: true).ownerEpoch == id.ownerEpoch + 1)
        #expect(try store.load(interactive: false).ownerEpoch == id.ownerEpoch + 1)
        #expect(try store.load(interactive: true).ownerEpoch == id.ownerEpoch + 2)
    }

    @Test func gate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HCWidgetPrivacyStore(directory: dir)
        var gate = HCWidgetPrivacyGate()
        func allowed(_ hash: String = "a", _ tag: String = "s", _ epoch: Int = 7,
                     _ now: Int64 = 99, _ redacted: Bool = false) -> Bool {
            store.currentGate()?.allowsPlaintext(contentRedacted: redacted, accountHash: hash,
                bindingTag: tag, privacyEpoch: epoch, nowMs: now) == true
        }
        #expect(!allowed())
        gate.apply(account: "a", tag: "s", epoch: 7, hidden: false, lease: 100)
        store.write(gate)
        #expect(allowed() && !allowed("b") && !allowed("a", "t") && !allowed("a", "s", 6))
        #expect(!allowed("a", "s", 7, 100) && !allowed("a", "s", 7, 99, true))
        gate.tighten()
        store.write(gate)
        #expect(!allowed() && gate.fullPreviewLeaseUntilMs == nil)
        gate.apply(account: "a", tag: "s", epoch: 1, hidden: false, lease: 100)
        #expect(gate.minPrivacyEpoch == 8)
        gate.apply(account: "a", tag: "new", epoch: nil, hidden: false, lease: 100)
        #expect(gate.minPrivacyEpoch == 1)
    }

    @Test func socketAndHash() async throws {
        #expect(APNsIdentityHashing.accountHash(normalizedServerURL: "https://example.com", userId: " u42 ") == "096ef27f70ecc78e")
        let url = try #require(URL(string: "https://example.com/base"))
        let socket = HappyClawWebSocketClient(baseURL: url, sessionToken: "x", deviceId: "abc")
        #expect(await socket.makeWebSocketURL()?.absoluteString == "wss://example.com/base/ws?device_id=abc&resume=1")
    }
}

private final class OwnershipSocket: EventTransportConnection {
    let input = AsyncStream.makeStream(of: EventTransportFrame.self)
    func open() async throws {}
    func receive() async throws -> EventTransportFrame {
        for await frame in input.stream { return frame }
        throw CancellationError()
    }
    func close() { input.continuation.finish() }
}

extension LiveActivityPushAndSnapshotV2Tests {
    @Test(.timeLimit(.minutes(1)))
    func ownershipRebindKeepsReplayCursor() async throws {
        let attempts = AsyncStream.makeStream(of: (URLRequest, OwnershipSocket).self)
        let socket = HappyClawWebSocketClient(baseURL: try #require(URL(string: "https://example.com")),
            sessionToken: "s", transportFactory: { request in
                let connection = OwnershipSocket()
                attempts.continuation.yield((request, connection))
                return connection
            }, sleepHandler: { _ in })
        var connections = attempts.stream.makeAsyncIterator()
        var frames = await socket.frames().makeAsyncIterator()
        let first = try #require(await connections.next())
        _ = await frames.next()
        first.1.input.continuation.yield(.text(#"{"type":"ws_resume_ack","latestSeq":37,"streamId":"stream"}"#))
        _ = await frames.next()
        await socket.setDeviceId("recovered", rebind: true)
        let rebound = try #require(await connections.next())
        #expect(rebound.0.url?.query == "device_id=recovered&resume=1&afterSeq=37&streamId=stream")
        await socket.disconnect()
    }
}
