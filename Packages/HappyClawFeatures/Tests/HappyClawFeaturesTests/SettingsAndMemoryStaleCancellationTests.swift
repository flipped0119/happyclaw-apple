import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct StaleGuardCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("Settings & Memory Stale-Response & Cancellation Guards", .timeLimit(.minutes(1)))
@MainActor
struct SettingsAndMemoryStaleCancellationTests {
    private func makeAccount(transport: StubHTTPTransport, defaults: UserDefaults) throws -> AccountSession {
        let url = try #require(URL(string: "https://stale-guard.example.com"))
        let store = AppStore(
            keychain: StaleGuardCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "fixture", transport: transport)
        return AccountSession(transports: store.transports, store: store)
    }

    private func awaitSignal(
        from stream: AsyncStream<Void>,
        continuation: AsyncStream<Void>.Continuation,
        timeoutSeconds: Double = 5
    ) async throws {
        let timer = DispatchWorkItem { continuation.finish() }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds, execute: timer)
        defer { timer.cancel() }
        var iter = stream.makeAsyncIterator()
        try #require(await iter.next() != nil, "Timed out waiting for concurrent request signal")
    }

    @Test("WorkspaceMemoryDetailScreenModel ignores late superseded reload and stays silent on cancellation")
    func memoryDetailStaleReloadAndCancellation() async throws {
        let suite = "hc-memory-detail-stale-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            releaseFirst.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let callCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            let index = callCount.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, #"{"item":{"id":"mem-1","title":"Stale Old Title","content":"old","revision":1}}"#)
            }
            return (200, #"{"item":{"id":"mem-1","title":"Fresh New Title","content":"new","revision":2}}"#)
        }

        let account = try makeAccount(transport: transport, defaults: defaults)
        let initial = WorkspaceMemoryItem(id: "mem-1", kind: .fact, title: "Initial", content: "v0", revision: 0)
        let model = WorkspaceMemoryDetailScreenModel(item: initial, workspaceJid: "web:alpha", accountID: account.id)

        // Start request #1 (slow), wait until it is in flight, then supersede with forced request #2
        let firstTask = Task { await model.reload(for: account) }
        try await awaitSignal(from: firstStarted.stream, continuation: firstStarted.continuation)

        await model.reload(for: account, force: true)
        #expect(model.item.title == "Fresh New Title")
        #expect(model.item.revision == 2)
        #expect(!model.isLoadingItem)

        // Now release slow request #1: its stale payload must NOT overwrite the fresher revision
        releaseFirst.continuation.finish()
        await firstTask.value
        #expect(model.item.title == "Fresh New Title")
        #expect(model.item.revision == 2)
        #expect(model.itemError == nil)
        #expect(!model.isLoadingItem)

        // URLError(.cancelled) stays completely silent and clears loading state
        transport.statusBodyHandler = { _ in throw URLError(.cancelled) }
        await model.reload(for: account, force: true)
        #expect(model.itemError == nil)
        #expect(!model.isLoadingItem)
        #expect(model.item.title == "Fresh New Title")
    }

    @Test("WorkspaceMemoryDetailScreenModel.loadVersions blocks stale pagination overwrite and silences URLError(.cancelled)")
    func memoryDetailVersionsGenerationGuard() async throws {
        let suite = "hc-memory-versions-stale-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            releaseFirst.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let callCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            let index = callCount.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, #"{"versions":[{"id":"mem-1","title":"Stale","revision":1}],"nextCursor":"stale-cursor"}"#)
            }
            return (200, #"{"versions":[{"id":"mem-1","title":"Latest","revision":3}],"nextCursor":"fresh-cursor"}"#)
        }

        let account = try makeAccount(transport: transport, defaults: defaults)
        let initial = WorkspaceMemoryItem(id: "mem-1", kind: .fact, title: "Initial", content: "v0", revision: 0)
        let model = WorkspaceMemoryDetailScreenModel(item: initial, workspaceJid: "web:alpha", accountID: account.id)

        let firstTask = Task { await model.loadVersions(for: account) }
        try await awaitSignal(from: firstStarted.stream, continuation: firstStarted.continuation)

        await model.loadVersions(for: account, force: true)
        #expect(model.versions.map(\.revision) == [3])
        #expect(model.nextCursor == "fresh-cursor")

        releaseFirst.continuation.finish()
        await firstTask.value
        #expect(model.versions.map(\.revision) == [3])
        #expect(model.nextCursor == "fresh-cursor")
        #expect(model.versionsError == nil)

        // URLError(.cancelled) stays silent
        transport.statusBodyHandler = { _ in throw URLError(.cancelled) }
        await model.loadVersions(for: account, force: true)
        #expect(model.versionsError == nil)
        #expect(!model.isLoadingVersions)
    }

    @Test("WorkspaceMemoryDetailScreenModel.cancelPending invalidates in-flight button pagination and allows reload on reappear")
    func memoryDetailCancelPendingInvalidatesManagedPagination() async throws {
        let suite = "hc-memory-cancel-pending-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let pageStarted = AsyncStream.makeStream(of: Void.self)
        let releasePage = AsyncStream.makeStream(of: Void.self)
        defer {
            pageStarted.continuation.finish()
            releasePage.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let callCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            let index = callCount.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                pageStarted.continuation.yield(())
                for await _ in releasePage.stream { break }
                return (200, #"{"versions":[{"id":"mem-1","title":"Late Stale","revision":1}],"nextCursor":"stale"}"#)
            }
            return (200, #"{"versions":[{"id":"mem-1","title":"Reappeared","revision":4}],"nextCursor":null}"#)
        }

        let account = try makeAccount(transport: transport, defaults: defaults)
        let initial = WorkspaceMemoryItem(id: "mem-1", kind: .fact, title: "Initial", content: "v0", revision: 0)
        let model = WorkspaceMemoryDetailScreenModel(item: initial, workspaceJid: "web:alpha", accountID: account.id)

        model.triggerLoadMoreVersions(for: account, cursor: "c1")
        try await awaitSignal(from: pageStarted.stream, continuation: pageStarted.continuation)
        #expect(model.isLoadingVersions)

        // Simulate view disappear while pagination request is still in flight
        model.cancelPending()
        #expect(!model.isLoadingVersions)

        // Even if the cancelled transport finishes with a stale payload, it must not mutate model
        releasePage.continuation.finish()
        await Task.yield()
        #expect(model.versions.isEmpty)
        #expect(model.nextCursor == nil)

        // Reappearing can load fresh versions without being blocked by stale loading state
        await model.loadVersions(for: account)
        #expect(model.versions.map(\.revision) == [4])
        #expect(!model.isLoadingVersions)
    }

    @Test("Re-entering MemoryDetailView after cancelPending bypasses stale coalesced in-flight GET without force:true")
    func memoryDetailReenterBypassesStaleCoalescedInFlightGET() async throws {
        let suite = "hc-memory-reenter-coalesce-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            releaseFirst.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let callCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            let index = callCount.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, #"{"item":{"id":"mem-1","title":"Stale In-Flight","content":"old","revision":1}}"#)
            }
            return (200, #"{"item":{"id":"mem-1","title":"Fresh After Reenter","content":"new","revision":5}}"#)
        }

        let account = try makeAccount(transport: transport, defaults: defaults)
        let initial = WorkspaceMemoryItem(id: "mem-1", kind: .fact, title: "Initial", content: "v0", revision: 0)
        let model = WorkspaceMemoryDetailScreenModel(item: initial, workspaceJid: "web:alpha", accountID: account.id)

        // Start initial view `.task` reload (force: false), then disappear while GET #1 is still in flight
        let initialTask = Task { await model.reload(for: account) }
        try await awaitSignal(from: firstStarted.stream, continuation: firstStarted.continuation)

        model.cancelPending()
        initialTask.cancel()

        // Simulate NavigationLink pop (old view cancelled) followed immediately by push creating a BRAND NEW
        // `@State` model instance while GET #1 is still in flight: new model must still bypass stale GET #1.
        let recreatedModel = WorkspaceMemoryDetailScreenModel(item: initial, workspaceJid: "web:alpha", accountID: account.id)
        await recreatedModel.reload(for: account)
        #expect(recreatedModel.item.title == "Fresh After Reenter")
        #expect(recreatedModel.item.revision == 5)
        #expect(callCount.withLock { $0 } == 2)

        // Release stale GET #1 and ensure neither the old nor the recreated model gets clobbered
        releaseFirst.continuation.finish()
        await initialTask.value
        #expect(model.item.revision == 0)
        #expect(recreatedModel.item.title == "Fresh After Reenter")
        #expect(recreatedModel.item.revision == 5)
    }

    @Test("UsageSummaryScreenModel, MonitorStatusScreenModel, and WorkspaceMemoryScreenModel stay silent on URLError(.cancelled)")
    func platformModelsSilentOnURLErrorCancelled() async throws {
        let suite = "hc-platform-cancel-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in throw URLError(.cancelled) }
        let account = try makeAccount(transport: transport, defaults: defaults)

        let usage = UsageSummaryScreenModel()
        await usage.load(for: account, force: true)
        #expect(usage.errorMessage == nil)
        #expect(!usage.isLoading)

        let monitor = MonitorStatusScreenModel()
        await monitor.load(for: account, force: true)
        #expect(monitor.errorMessage == nil)
        #expect(!monitor.isLoading)

        let memory = WorkspaceMemoryScreenModel()
        await memory.load(for: account, workspaceJid: "web:alpha", force: true)
        #expect(memory.errorMessage == nil)
        #expect(!memory.isLoading)
    }
}
