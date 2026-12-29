import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

/// Each ephemeral session uses its own host. Hold only the first response so an
/// unexpected second request fails the count assertion without hanging the test.
private final class TracePrefetchProtocol: URLProtocol, @unchecked Sendable {
    struct RequestHandle: @unchecked Sendable {
        let proto: TracePrefetchProtocol
        func respond(status: Int) { proto.respond(status: status) }
    }

    final class Scenario: Sendable {
        let first = AsyncStream<RequestHandle>.makeStream()
        let count = LockedBox(0)
        let nextStatus = LockedBox(200)
    }

    static let scenarios = LockedBox<[String: Scenario]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host, let scenario = Self.scenarios.value[host] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let number = scenario.count.withLock { count in
            count += 1
            return count
        }
        if number == 1 {
            scenario.first.continuation.yield(RequestHandle(proto: self))
            scenario.first.continuation.finish()
        } else {
            respond(status: scenario.nextStatus.value)
        }
    }

    override func stopLoading() {}

    func respond(status: Int) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = status == 200 ? #"{"turn_id":"t","thinking":"done"}"# : #"{"error":"denied"}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite("Turn trace prefetch stability")
struct TurnTracePrefetchStabilityTests {
    private typealias Traces = TurnTraceAndFollowUpsCoordinator
    private let scenario = TracePrefetchProtocol.Scenario()
    private let name: String
    private let host: String
    private let defaults: UserDefaults
    private let session: URLSession
    private let store: AppStore
    private let key: String
    private let message = ChatMessage(
        id: "m", chatJid: "web:w#agent:s", sender: "assistant", senderName: "HappyClaw",
        content: "reply", timestamp: "2026-12-12T15:43:00Z", isFromMe: true, turnId: "t", hasTrace: true
    )

    init() throws {
        let name = "trace-\(UUID().uuidString.lowercased())"
        let host = "\(name).example"
        let url = try #require(URL(string: "https://\(host)"))
        let defaults = try #require(TestDefaults.suite(named: name))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TracePrefetchProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: session,
            autoRestore: false, enableWebSocket: false, persistsSessionState: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "test", session: session)
        self.name = name
        self.host = host
        self.defaults = defaults
        self.session = session
        self.store = store
        self.key = store.turnTraceCacheKey(chatJid: message.chatJid, turnId: "t")
        TracePrefetchProtocol.scenarios.withLock { $0[host] = scenario }
    }

    private func cleanUp() {
        scenario.first.continuation.finish()
        store.taskScope.cancelAll()
        session.invalidateAndCancel()
        TracePrefetchProtocol.scenarios.withLock { $0.removeValue(forKey: host) }
        defaults.removePersistentDomain(forName: name)
    }

    private func startPrefetch() async throws -> (Task<Void, Never>, TracePrefetchProtocol.RequestHandle) {
        let prefetch = Task { @MainActor in
            defer { scenario.first.continuation.finish() }
            await Traces.loadTurnTrace(for: message, isPrefetch: true, store: store)
        }
        var iterator = scenario.first.stream.makeAsyncIterator()
        let first = await iterator.next()
        let request = try #require(first)
        #expect(store.turnTraceInFlightTasks[key] != nil)
        #expect(!store.turnTraceLoadingKeys.contains(key))
        return (prefetch, request)
    }

    @Test func silentPrefetchCachesTrace() async throws {
        defer { cleanUp() }
        let (prefetch, request) = try await startPrefetch()
        request.respond(status: 200)
        await prefetch.value
        #expect(store.turnTracesByKey[key]?.thinking == "done")
        #expect(!store.turnTraceLoadingKeys.contains(key))
        #expect(store.turnTraceInFlightTasks[key] == nil)
        #expect(scenario.count.value == 1)
    }

    @Test(arguments: [200, 403])
    func explicitWaiterSharesPrefetch(status: Int) async throws {
        defer { cleanUp() }
        let (prefetch, request) = try await startPrefetch()
        let originalID = store.turnTraceInFlightTasks[key]?.id
        // The main actor can run this only once the explicit load suspends.
        let release = Task { @MainActor in
            #expect(store.turnTraceLoadingKeys.contains(key))
            #expect(store.turnTraceInFlightTasks[key]?.id == originalID)
            request.respond(status: status)
        }
        await Traces.loadTurnTrace(for: message, isPrefetch: false, store: store)
        await release.value
        await prefetch.value
        #expect(scenario.count.value == 1)
        #expect(!store.turnTraceLoadingKeys.contains(key))
        #expect(store.turnTraceInFlightTasks[key] == nil)
        #expect(store.turnTraceFailedKeys.contains(key) == (status == 403))
        if status == 200 {
            #expect(store.turnTracesByKey[key]?.thinking == "done")
        } else {
            #expect(store.turnTracesByKey[key] == nil)
        }
    }

    @Test func cancellingPrefetchCallerDoesNotCancelSharedRequest() async throws {
        defer { cleanUp() }
        let (prefetch, request) = try await startPrefetch()
        prefetch.cancel()
        let release = Task { @MainActor in
            #expect(store.turnTraceLoadingKeys.contains(key))
            request.respond(status: 200)
        }
        await Traces.loadTurnTrace(for: message, force: true, store: store)
        await release.value
        await prefetch.value
        #expect(scenario.count.value == 1)
        #expect(store.turnTracesByKey[key]?.thinking == "done")
        #expect(!store.turnTraceLoadingKeys.contains(key))
        #expect(!store.turnTraceFailedKeys.contains(key))
    }

    @Test func silentFailureThenExplicitFailureAndForcedRetry() async throws {
        defer { cleanUp() }
        let (prefetch, request) = try await startPrefetch()
        request.respond(status: 403)
        await prefetch.value
        #expect(!store.turnTraceFailedKeys.contains(key))
        #expect(!store.turnTraceLoadingKeys.contains(key))
        #expect(store.turnTracesByKey[key] == nil)

        scenario.nextStatus.value = 403
        await Traces.loadTurnTrace(for: message, store: store)
        #expect(store.turnTraceFailedKeys.contains(key))
        #expect(!store.turnTraceLoadingKeys.contains(key))

        scenario.nextStatus.value = 200
        await Traces.loadTurnTrace(for: message, force: true, store: store)
        #expect(store.turnTracesByKey[key]?.thinking == "done")
        #expect(!store.turnTraceFailedKeys.contains(key))
        #expect(!store.turnTraceLoadingKeys.contains(key))
        #expect(store.turnTraceInFlightTasks[key] == nil)
        #expect(scenario.count.value == 3)
    }
}
