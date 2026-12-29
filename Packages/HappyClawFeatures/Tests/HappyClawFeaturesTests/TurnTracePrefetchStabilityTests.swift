import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

/// Holds only the first response so an unexpected second request fails the count
/// assertion without hanging the test.
private final class TracePrefetchScenario: Sendable {
    let firstArrived = AsyncStream<Void>.makeStream()
    let firstResponse = AsyncStream<Int>.makeStream()
    let count = LockedBox(0)
    let nextStatus = LockedBox(200)

    func respondFirst(status: Int) {
        firstResponse.continuation.yield(status)
        firstResponse.continuation.finish()
    }

    func finish() {
        firstArrived.continuation.finish()
        firstResponse.continuation.finish()
    }
}

@MainActor
@Suite("Turn trace prefetch stability")
struct TurnTracePrefetchStabilityTests {
    private typealias Traces = TurnTraceAndFollowUpsCoordinator
    private let scenario = TracePrefetchScenario()
    private let name: String
    private let defaults: UserDefaults
    private let store: AppStore
    private let key: String
    private let message = ChatMessage(
        id: "m", chatJid: "web:w#agent:s", sender: "assistant", senderName: "HappyClaw",
        content: "reply", timestamp: "2026-12-12T15:43:00Z", isFromMe: true, turnId: "t", hasTrace: true
    )

    init() throws {
        let name = "trace-\(UUID().uuidString.lowercased())"
        let url = try #require(URL(string: "https://\(name).example"))
        let defaults = try #require(TestDefaults.suite(named: name))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let scenario = self.scenario
        let transport = StubHTTPTransport { request in
            let number = scenario.count.withLock { count in
                count += 1
                return count
            }
            let status: Int
            if number == 1 {
                scenario.firstArrived.continuation.yield(())
                scenario.firstArrived.continuation.finish()
                var iterator = scenario.firstResponse.stream.makeAsyncIterator()
                guard let resolved = await iterator.next() else {
                    throw CancellationError()
                }
                status = resolved
            } else {
                status = scenario.nextStatus.value
            }
            let body = status == 200 ? #"{"turn_id":"t","thinking":"done"}"# : #"{"error":"denied"}"#
            return StubHTTPTransport.response(for: request, status: status, body: body)
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false, persistsSessionState: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
        self.name = name
        self.defaults = defaults
        self.store = store
        self.key = store.turnTraceCacheKey(chatJid: message.chatJid, turnId: "t")
    }

    private func cleanUp() {
        scenario.finish()
        store.taskScope.cancelAll()
        defaults.removePersistentDomain(forName: name)
    }

    private func startPrefetch() async throws -> Task<Void, Never> {
        let prefetch = Task { @MainActor in
            defer { scenario.firstArrived.continuation.finish() }
            await Traces.loadTurnTrace(for: message, isPrefetch: true, store: store)
        }
        var iterator = scenario.firstArrived.stream.makeAsyncIterator()
        let arrived = await iterator.next()
        try #require(arrived != nil)
        #expect(store.turnTraceInFlightTasks[key] != nil)
        #expect(!store.turnTraceLoadingKeys.contains(key))
        return prefetch
    }

    @Test func silentPrefetchCachesTrace() async throws {
        defer { cleanUp() }
        let prefetch = try await startPrefetch()
        scenario.respondFirst(status: 200)
        await prefetch.value
        #expect(store.turnTracesByKey[key]?.thinking == "done")
        #expect(!store.turnTraceLoadingKeys.contains(key))
        #expect(store.turnTraceInFlightTasks[key] == nil)
        #expect(scenario.count.value == 1)
    }

    @Test(arguments: [200, 403])
    func explicitWaiterSharesPrefetch(status: Int) async throws {
        defer { cleanUp() }
        let prefetch = try await startPrefetch()
        let originalID = store.turnTraceInFlightTasks[key]?.id
        // The main actor can run this only once the explicit load suspends.
        let release = Task { @MainActor in
            #expect(store.turnTraceLoadingKeys.contains(key))
            #expect(store.turnTraceInFlightTasks[key]?.id == originalID)
            scenario.respondFirst(status: status)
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
        let prefetch = try await startPrefetch()
        prefetch.cancel()
        let release = Task { @MainActor in
            #expect(store.turnTraceLoadingKeys.contains(key))
            scenario.respondFirst(status: 200)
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
        let prefetch = try await startPrefetch()
        scenario.respondFirst(status: 403)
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
