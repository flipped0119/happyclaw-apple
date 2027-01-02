import Foundation
import Testing
@testable import HappyClawCore

@Suite("FLP-526 HCStopSendGuard & HCRemoteImageDiskCache")
struct HCStopSendGuardTests {
    // MARK: - HCStopSendGuard

    @Test("beginStop enters stopping immediately, suppresses duplicates within 10s, and recovers for liveness after 10s")
    func stopPatienceImmediateFeedbackAndRecovery() {
        var guardState = HCStopSendGuard()
        #expect(!guardState.isStopping(isGenerating: true, now: 100.0))
        // Ignoring stop while not generating
        let ignoredWhenIdle = guardState.beginStop(isGenerating: false, now: 100.0)
        #expect(!ignoredWhenIdle)

        // First tap while generating enters stopping on frame 0
        let firstStop = guardState.beginStop(isGenerating: true, now: 100.0)
        #expect(firstStop)
        #expect(guardState.isStopping(isGenerating: true, now: 100.0))
        #expect(guardState.isStopping(isGenerating: true, now: 109.99))
        #expect(guardState.remainingStopPatience(isGenerating: true, now: 104.0) == 6.0)

        // Duplicate tap within 10s patience is suppressed
        let duplicateStop = guardState.beginStop(isGenerating: true, now: 105.0)
        #expect(!duplicateStop)
        #expect(guardState.stoppedAt == 100.0)

        // After 10s patience expires, Stop is offered again to prevent a stuck UI
        #expect(!guardState.isStopping(isGenerating: true, now: 110.0))
        #expect(guardState.remainingStopPatience(isGenerating: true, now: 110.0) == nil)
        let retryStop = guardState.beginStop(isGenerating: true, now: 110.0)
        #expect(retryStop)
        #expect(guardState.isStopping(isGenerating: true, now: 110.5))
    }

    @Test("Natural generation end enables 350ms touch send guard; stop-triggered end enables 450ms guard")
    func coyoteTimeWindowsForNaturalEndAndStoppedEnd() {
        var guardState = HCStopSendGuard()

        // 1. Natural end -> 350ms guard
        guardState.generationChanged(wasGenerating: false, isGenerating: true, now: 10.0)
        guardState.generationChanged(wasGenerating: true, isGenerating: false, now: 20.0)
        #expect(!guardState.endedByStop)
        #expect(guardState.isTapGuarded(isGenerating: false, now: 20.0))
        #expect(guardState.isTapGuarded(isGenerating: false, now: 20.34))
        #expect(!guardState.isTapGuarded(isGenerating: false, now: 20.35))
        #expect(guardState.remainingGuard(isGenerating: false, now: 20.35) == nil)

        // 2. New generation clears previous guard
        guardState.generationChanged(wasGenerating: false, isGenerating: true, now: 20.1)
        #expect(!guardState.isTapGuarded(isGenerating: false, now: 20.2))

        // 3. Stop-triggered end -> 450ms guard
        let stopped = guardState.beginStop(isGenerating: true, now: 30.0)
        #expect(stopped)
        guardState.generationChanged(wasGenerating: true, isGenerating: false, now: 30.5)
        #expect(guardState.endedByStop)
        #expect(guardState.isTapGuarded(isGenerating: false, now: 30.5))
        #expect(guardState.isTapGuarded(isGenerating: false, now: 30.94))
        #expect(!guardState.isTapGuarded(isGenerating: false, now: 30.95))

        // 4. Reset clears all state
        guardState.reset()
        #expect(!guardState.isTapGuarded(isGenerating: false, now: 30.6))
        #expect(!guardState.isStopping(isGenerating: true, now: 30.6))
    }

    // MARK: - HCRemoteImageDiskCache

    @Test("Remote image disk cache isolates accounts, enforces LRU eviction, and clears on removeAll")
    func remoteImageDiskCacheAccountIsolationLRUAndRemoval() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-remote-img-lru-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let accountA = HCRemoteImageDiskCache(accountHash: "account-a", baseDirectory: root, capacityBytes: 1_000, maxEntryBytes: 600)
        let accountB = HCRemoteImageDiskCache(accountHash: "account-b", baseDirectory: root, capacityBytes: 1_000, maxEntryBytes: 600)

        let url1 = try #require(URL(string: "https://cdn.example.com/1.png"))
        let url2 = try #require(URL(string: "https://cdn.example.com/2.png"))
        let url3 = try #require(URL(string: "https://cdn.example.com/3.png"))

        let data1 = Data(repeating: 0x11, count: 400)
        let data2 = Data(repeating: 0x22, count: 400)
        let data3 = Data(repeating: 0x33, count: 400)

        #expect(accountA.store(data1, for: url1))
        #expect(accountA.contains(url: url1))
        #expect(!accountB.contains(url: url1))
        #expect(accountB.load(for: url1) == nil)

        // Ensure url2 has an older mtime than url1 after touching url1, so url2 is evicted first.
        #expect(accountA.store(data2, for: url2))
        let file2 = accountA.directory.appending(component: HCRemoteImageDiskCache.key(for: url2))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file2.path)
        let file1 = accountA.directory.appending(component: HCRemoteImageDiskCache.key(for: url1))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: file1.path)

        // Storing 400 bytes pushes total to 1200 > 1000 -> evicts LRU (url2), keeps url1 and url3.
        #expect(accountA.store(data3, for: url3))
        #expect(accountA.currentTotalBytes() <= 1_000)
        #expect(!accountA.contains(url: url2))
        #expect(accountA.load(for: url1) == data1)
        #expect(accountA.load(for: url3) == data3)

        // Fresh instance on the same account/root immediately sees persisted entries synchronously.
        let relaunchedA = HCRemoteImageDiskCache(accountHash: "account-a", baseDirectory: root, capacityBytes: 1_000, maxEntryBytes: 600)
        #expect(relaunchedA.contains(url: url1))
        #expect(relaunchedA.load(for: url3) == data3)

        // removeAll wipes account A without disturbing account B.
        #expect(accountB.store(data2, for: url2))
        accountA.removeAll()
        #expect(!accountA.contains(url: url1))
        #expect(accountA.load(for: url1) == nil)
        #expect(accountB.load(for: url2) == data2)
    }

    @Test("Remote image disk cache rejects symlink directory and symlink file escape attempts")
    func remoteImageDiskCacheRejectsSymlinkEscape() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-remote-img-symlink-\(UUID().uuidString)", isDirectory: true)
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-remote-img-outside-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secretFile = outside.appending(component: "secret.txt")
        try Data("do-not-delete-or-read".utf8).write(to: secretFile)

        // 1. Symlinked cache directory pointing outside baseDirectory must be refused on store/load/removeAll.
        let cache1 = HCRemoteImageDiskCache(accountHash: "symlink-dir-acct", baseDirectory: root)
        let parentDir = cache1.directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cache1.directory, withDestinationURL: outside)

        let url = try #require(URL(string: "https://cdn.example.com/pic.png"))
        #expect(!cache1.store(Data(repeating: 0xAA, count: 64), for: url))
        #expect(cache1.load(for: url) == nil)
        cache1.removeAll()
        // Outside directory and its file must survive untouched.
        #expect(FileManager.default.fileExists(atPath: secretFile.path))

        // 2. Symlinked file inside a normal cache directory must be refused on load and store.
        let cache2 = HCRemoteImageDiskCache(accountHash: "symlink-file-acct", baseDirectory: root)
        try FileManager.default.createDirectory(at: cache2.directory, withIntermediateDirectories: true)
        let keyFile = cache2.directory.appending(component: HCRemoteImageDiskCache.key(for: url))
        try FileManager.default.createSymbolicLink(at: keyFile, withDestinationURL: secretFile)

        #expect(!cache2.contains(url: url))
        #expect(cache2.load(for: url) == nil)
        #expect(!cache2.store(Data(repeating: 0xBB, count: 64), for: url))
        #expect((try? Data(contentsOf: secretFile)) == Data("do-not-delete-or-read".utf8))
    }
}
