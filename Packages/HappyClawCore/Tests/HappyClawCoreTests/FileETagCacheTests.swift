import Foundation
import HappyClawCore
import Testing

struct FileETagCacheTests {
    @Test func lru() {
        let rows = [2, 1, 3].map { value in
            FileETagCacheEntry(cacheKey: String(value), filename: "file", etag: "tag", contentType: nil,
                               sizeBytes: 2, lastAccessAt: Date(timeIntervalSince1970: Double(value)))
        }
        let evicted = FileETagCachePolicy.evictionTargets(entries: rows, addingBytes: 3, maxTotalBytes: 5)
        #expect(evicted.map(\.cacheKey) == ["1", "2"])
        #expect(FileETagCachePolicy.evictionTargets(entries: rows, addingBytes: 0, maxTotalBytes: 6).isEmpty)
    }

    @Test func diskLifecycle() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = FileETagCachePolicy(maxTotalBytes: 4, maxSingleEntryBytes: 3)
        let cache = FileETagDiskCache(accountHash: "alice", baseDirectory: root, policy: policy)
        let bytes = Data([1, 2])
        await cache.store(key: "a", etag: "old", contentType: "image/png", data: bytes)
        await cache.touch(forKey: "a", etag: "next", expectedETag: "old")
        await cache.touch(forKey: "a", etag: "stale", expectedETag: "old")
        let restored = FileETagDiskCache(accountHash: "alice", baseDirectory: root, policy: policy)
        let hit = try #require(await restored.load(forKey: "a"))
        #expect(hit.etag == "next" && hit.data == bytes && hit.contentType == "image/png")
        let other = FileETagDiskCache(accountHash: "bob", baseDirectory: root)
        #expect(await other.load(forKey: "a") == nil)
        await other.store(key: "a", etag: "other", contentType: nil, data: bytes)
        await restored.store(key: "a", etag: "new", contentType: nil, data: Data([3, 4]))
        #expect(await restored.load(forKey: "a")?.data == Data([3, 4]))
        await restored.store(key: "b", etag: "b", contentType: nil, data: Data([1, 2, 3]))
        #expect(await restored.load(forKey: "a") == nil)
        #expect(await restored.load(forKey: "b")?.etag == "b")
        await restored.store(key: "b", etag: "big", contentType: nil, data: Data(count: 4))
        #expect(await restored.load(forKey: "b") == nil)
        await restored.clearAll()
        #expect(!FileManager.default.fileExists(atPath: restored.directory.path))
        #expect(await other.load(forKey: "a")?.etag == "other")
        let off = FileETagDiskCache(accountHash: "demo", baseDirectory: root, enabled: false)
        await off.store(key: "a", etag: "a", contentType: nil, data: bytes)
        #expect(!FileManager.default.fileExists(atPath: off.directory.path))
    }

    @Test func corruption() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FileETagDiskCache(accountHash: "alice", baseDirectory: root)
        for missing in [true, false] {
            await cache.store(key: "a", etag: "tag", contentType: nil, data: Data([1]))
            let files = try FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)
            let file = try #require(files.first { $0.lastPathComponent != "index.json" })
            if missing { try FileManager.default.removeItem(at: file) }
            else { try Data([2]).write(to: file) }
            #expect(await cache.load(forKey: "a") == nil)
        }
        try Data([0]).write(to: cache.directory.appending(component: "index.json"))
        let restored = FileETagDiskCache(accountHash: "alice", baseDirectory: root)
        #expect(await restored.load(forKey: "a") == nil)
        await restored.store(key: "a", etag: "ok", contentType: nil, data: Data([3]))
        #expect(await restored.load(forKey: "a")?.etag == "ok")
    }
}
