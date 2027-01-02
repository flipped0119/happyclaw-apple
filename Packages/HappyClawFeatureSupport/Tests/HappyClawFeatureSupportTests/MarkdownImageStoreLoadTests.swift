import Foundation
import Testing
import HappyClawSession
@testable import HappyClawFeatureSupport

/// A fake remote fetch: counts calls, holds them until `open()`, and records cancellation.
/// Gate waiters are woken by continuations rather than polling.
private actor FetchGate {
    private(set) var calls = 0
    private(set) var sawCancel = false
    private var isOpen = false
    private var held: [Int: CheckedContinuation<Bool, Never>] = [:]
    private typealias Watcher = (condition: @Sendable (Int, Bool) -> Bool, resume: CheckedContinuation<Void, Never>)
    private var watchers: [Watcher] = []
    private var nextID = 0

    func open() {
        isOpen = true
        for c in held.values { c.resume(returning: true) }
        held = [:]
    }

    func fetch() async -> Data? {
        calls += 1; notify()
        let id = nextID; nextID += 1
        let opened = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if isOpen || Task.isCancelled { c.resume(returning: isOpen) } else { held[id] = c }
            }
        } onCancel: { Task { await self.cancel(id) } }
        if !opened { sawCancel = true; notify(); return nil }
        return Data([1, 2, 3])
    }

    private func cancel(_ id: Int) { held.removeValue(forKey: id)?.resume(returning: false) }

    /// Suspends until `condition(calls, sawCancel)` holds; woken on every state change.
    func until(_ condition: @escaping @Sendable (Int, Bool) -> Bool) async {
        if condition(calls, sawCancel) { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in watchers.append((condition, c)) }
    }

    private func notify() {
        var waiting: [Watcher] = []
        for w in watchers {
            if w.condition(calls, sawCancel) { w.resume.resume() } else { waiting.append(w) }
        }
        watchers = waiting
    }
}

@MainActor
struct MarkdownImageStoreLoadTests {
    private let url = URL(string: "https://example.com/a.png")!

    #if DEBUG
    @Test func rowsShowingTheSameImageShareOneDownload() async {
        let gate = FetchGate()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        let scope = AccountTaskScope()
        let first = Task { await store.load(.remote(url), workspace: nil, scope: scope) }
        let second = Task { await store.load(.remote(url), workspace: nil, scope: scope) }
        await gate.until { calls, _ in calls == 1 }
        // Wait for the second row to join the running request, so a later cache hit can't fake sharing.
        for _ in 0..<1_000 where store.waiterCount(forRemote: url) < 2 { await Task.yield() }
        #expect(store.waiterCount(forRemote: url) == 2)
        await gate.open()
        #expect(await first.value == Data([1, 2, 3]))
        #expect(await second.value == Data([1, 2, 3]))
        #expect(await gate.calls == 1)
    }
    #endif

    @Test func downloadIsCancelledWhenTheLastRowLeaves() async {
        let gate = FetchGate()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        let row = Task { await store.load(.remote(url), workspace: nil, scope: AccountTaskScope()) }
        await gate.until { calls, _ in calls == 1 }
        row.cancel()
        #expect(await row.value == nil)
        await gate.until { _, cancelled in cancelled }
    }

    @Test func loadedBytesAreCachedForTheAccount() async {
        let gate = FetchGate()
        await gate.open()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        let scope = AccountTaskScope()
        #expect(await store.load(.remote(url), workspace: nil, scope: scope) != nil)
        #expect(await store.load(.remote(url), workspace: nil, scope: scope) != nil)
        #expect(await gate.calls == 1)
    }

    @Test func resultsForAClosedAccountAreNotCached() async {
        let gate = FetchGate()
        await gate.open()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        let closed = AccountTaskScope()
        closed.cancelAll()
        // Closed accounts exit before dispatching any remote request or mutating cache.
        #expect(await store.load(.remote(url), workspace: nil, scope: closed) == nil)
        #expect(await gate.calls == 0)
        #expect(store.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) == nil)

        // Closing an account while a remote download is already in flight must not cache its late bytes.
        let inFlightGate = FetchGate()
        let inFlightStore = MarkdownImageStore(remoteFetcher: { _ in await inFlightGate.fetch() })
        let closingScope = AccountTaskScope()
        let task = Task { await inFlightStore.load(.remote(url), workspace: nil, scope: closingScope) }
        await inFlightGate.until { calls, _ in calls == 1 }
        closingScope.cancelAll()
        await inFlightGate.open()
        #expect(await task.value == nil)
        #expect(inFlightStore.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) == nil)

        // An active account fetches once and caches cleanly.
        #expect(await store.load(.remote(url), workspace: nil, scope: AccountTaskScope()) != nil)
        #expect(await gate.calls == 1)
    }

    @Test func plainHTTPIsNeverFetched() async {
        let gate = FetchGate()
        await gate.open()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        #expect(await store.load(.remote(URL(string: "http://example.com/a.png")!), workspace: nil, scope: AccountTaskScope()) == nil)
        #expect(await gate.calls == 0)
    }
}
