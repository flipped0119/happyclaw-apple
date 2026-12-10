import Foundation
import Testing
import HappyClawSession
@testable import HappyClawFeatures

/// A fake remote fetch: counts calls, holds them until `open()`, and records cancellation.
private actor FetchGate {
    private(set) var calls = 0
    private(set) var sawCancel = false
    private var isOpen = false
    func open() { isOpen = true }

    func fetch() async -> Data? {
        calls += 1
        while !isOpen {
            if Task.isCancelled { sawCancel = true; return nil }
            await Task.yield()
        }
        return Data([1, 2, 3])
    }
}

/// Yields until `condition` holds (bounded so a regression fails instead of hanging).
private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<100_000 {
        if await condition() { return true }
        await Task.yield()
    }
    return false
}

@MainActor
struct MarkdownImageStoreLoadTests {
    private let url = URL(string: "https://example.com/a.png")!

    @Test func rowsShowingTheSameImageShareOneDownload() async {
        let gate = FetchGate()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        let scope = AccountTaskScope()
        let first = Task { await store.load(.remote(url), workspace: nil, scope: scope) }
        let second = Task { await store.load(.remote(url), workspace: nil, scope: scope) }
        #expect(await eventually { await gate.calls == 1 })
        await Task.yield()
        await gate.open()
        #expect(await first.value == Data([1, 2, 3]))
        #expect(await second.value == Data([1, 2, 3]))
        #expect(await gate.calls == 1)
    }

    @Test func downloadIsCancelledWhenTheLastRowLeaves() async {
        let gate = FetchGate()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        let row = Task { await store.load(.remote(url), workspace: nil, scope: AccountTaskScope()) }
        #expect(await eventually { await gate.calls == 1 })
        row.cancel()
        #expect(await row.value == nil)
        #expect(await eventually { await gate.sawCancel })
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
        #expect(await store.load(.remote(url), workspace: nil, scope: closed) == nil)
        #expect(store.cachedData(forKey: MarkdownImageStore.remoteCacheKey(url)) == nil)
        #expect(await store.load(.remote(url), workspace: nil, scope: AccountTaskScope()) != nil)
        #expect(await gate.calls == 2)
    }

    @Test func plainHTTPIsNeverFetched() async {
        let gate = FetchGate()
        await gate.open()
        let store = MarkdownImageStore(remoteFetcher: { _ in await gate.fetch() })
        #expect(await store.load(.remote(URL(string: "http://example.com/a.png")!), workspace: nil, scope: AccountTaskScope()) == nil)
        #expect(await gate.calls == 0)
    }
}
